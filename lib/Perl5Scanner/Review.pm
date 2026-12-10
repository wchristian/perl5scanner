package Perl5Scanner::Review;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use Cpanel::JSON::XS 'decode_json';
use Path::Tiny 'path';
use POSIX ();
use Perl5Scanner::Files qw( read_json write_json now_iso today );

our @EXPORT_OK = qw( pending_reviews reviews_started_today review_entry pr_markdown );

=head1 NAME

Perl5Scanner::Review - run Claude Code on queued pull request revisions

=head1 SYNOPSIS

    my @pending = pending_reviews($config);
    review_entry( $config, $_ ) for @pending;

Each review happens in C<reviews/E<lt>numberE<gt>/E<lt>shaE<gt>/> under the state
directory, which holds only C<pr.md> (title, author, commits and description) and
C<pr.diff>. Claude Code runs there with the settings file from the configuration,
which allows nothing but reading files in that directory, and its answer becomes
C<review.md>. C<meta.json> records attempts, status, cost and permission denials,
and C<claude.json> the raw output.

=cut

sub pending_reviews ($config) {
    my $state_dir = path( $config->{state_dir} );
    my @pending;
    my $queue = $state_dir->child("queue");
    return if not $queue->exists;
    for my $pr_dir ( grep -d, $queue->children ) {
        for my $sha_dir ( $pr_dir->children ) {
            next if not $sha_dir->child("pr.json")->exists;
            my $dir  = $state_dir->child( reviews => $pr_dir->basename, $sha_dir->basename );
            my $meta = read_json( $dir->child("meta.json"), {} );
            next
              if $dir->child("review.md")->exists
              or ( $meta->{attempts} // 0 ) >= $config->{review_attempts};
            push @pending, { queue_dir => $sha_dir, dir => $dir, number => $pr_dir->basename };
        }
    }
    return sort { $b->{number} <=> $a->{number} } @pending;
}

sub reviews_started_today ($config) {
    my $reviews = path( $config->{state_dir} )->child("reviews");
    return 0 if not $reviews->exists;
    my $today = today();
    return scalar grep +( ( read_json($_)->{last_attempt_at} // "" ) =~ /\A\Q$today/ ),
      grep $_->exists, map $_->child("meta.json"), map $_->children, grep -d, $reviews->children;
}

=head2 review_entry

    my $meta = review_entry( $config, $pending );

Reviews one pending revision and returns its C<meta.json> data.

=cut

sub review_entry ( $config, $pending ) {
    my ( $queue_dir, $dir ) = $pending->@{qw( queue_dir dir )};
    my $pull = read_json( $queue_dir->child("pr.json") );
    $dir->mkpath;
    my $meta = read_json( $dir->child("meta.json"), {} );
    $meta->{attempts}++;
    $meta->{last_attempt_at} = now_iso();
    $meta->{model}           = $config->{model};

    if ( $pull->{too_large} ) {
        $dir->child("review.md")
          ->spew_utf8( "The diff has $pull->{diff_bytes} bytes,"
              . " more than the limit of $config->{max_diff_bytes}, so it was not reviewed.\n" );
        $meta->@{qw( status reviewed_at )} = ( "too_large", now_iso() );
        write_json( $dir->child("meta.json"), $meta );
        return $meta;
    }

    $dir->child("pr.md")->spew_utf8( pr_markdown($pull) );
    $queue_dir->child("pr.diff")->copy( $dir->child("pr.diff") );
    my $output = $dir->child("claude.json");
    my $exit   = run_in_dir(
        $dir, $output, "timeout", $config->{review_timeout}, "claude", "-p",
        path( $config->{prompt} )->slurp_utf8,
        "--model"         => $config->{model},
        "--output-format" => "json",
        "--settings"      => $config->{claude_settings},
    );
    record_result( $dir, $meta, $exit, $output );
    write_json( $dir->child("meta.json"), $meta );
    return $meta;
}

sub record_result ( $dir, $meta, $exit, $output ) {
    my $result = {};
    try { $result = decode_json( $output->slurp_raw ) }
    catch ($error) { $meta->{error} = "unreadable Claude Code output: $error" }
    $meta->{exit_code}          = $exit;
    $meta->{cost_usd}           = $result->{total_cost_usd};
    $meta->{permission_denials} = $result->{permission_denials} // [];
    if ( $exit or $result->{is_error} or not length( $result->{result} // "" ) ) {
        $meta->{status} = "failed";
        return;
    }
    $dir->child("review.md")->spew_utf8( $result->{result} );
    $meta->@{qw( status reviewed_at )} = ( "reviewed", now_iso() );
    return;
}

sub run_in_dir ( $dir, $output, @command ) {
    my $pid = fork;
    die "fork failed: $!\n" if not defined $pid;
    if ( not $pid ) {
        chdir $dir
          and open( STDIN,  "<", "/dev/null" )
          and open( STDOUT, ">", $output )
          and exec { $command[0] } @command;
        warn "could not run $command[0] in $dir: $!\n";
        POSIX::_exit(127);
    }
    waitpid $pid, 0;
    return $? >> 8;
}

=head2 pr_markdown

Returns the pull request's metadata, commits and description as the Markdown
file Claude reads.

=cut

sub pr_markdown ($pull) {
    my $commits = join "", map "### $_->{sha}\n\n$_->{message}\n\n", $pull->{commits}->@*;
    return <<~"END";
    # Pull request #$pull->{number}: $pull->{title}

    - Author: $pull->{author} (GitHub author association: $pull->{author_association})
    - URL: $pull->{url}
    - Base commit: $pull->{base_sha}
    - Head commit: $pull->{head_sha}

    ## Commits, oldest first

    $commits## Description by the author

    $pull->{body}
    END
}

1;
