package Perl5Scanner::Review;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use Cpanel::JSON::XS 'decode_json';
use Path::Tiny 'path';
use POSIX ();
use Perl5Scanner::Files qw( read_json write_json now_iso today );

our @EXPORT_OK = qw( pending_reviews reviews_started_today review_entry pr_markdown parse_review
  fill_prompt json_answer run_in_dir main_model %categories );

=head1 NAME

Perl5Scanner::Review - run Claude Code on queued pull requests

=head1 SYNOPSIS

    my @pending = pending_reviews($config);
    review_entry( $config, $_ ) for @pending;

Each review happens in C<reviews/E<lt>numberE<gt>/E<lt>shaE<gt>/> under the state
directory, which holds only C<pr.md> (metadata, commits, description and
discussion) and C<pr.diff>. Claude Code runs there with the settings file from
the configuration, which allows nothing but reading files in that directory and
in the blead checkout. Its answer must be the JSON object described in the
prompt; L</parse_review> checks it, and it becomes C<review.json>. C<meta.json>
records attempts, status, cost, permission denials and the blead commit, and
C<claude.json> the raw output.

=cut

our %categories = (
    stopper     => "show stopper",
    code        => "code",
    test        => "test",
    doc         => "documentation",
    comment     => "comment",
    contributor => "for the contributor",
);
my %severities = map +( $_ => 1 ), qw( high med low );

=head2 pending_reviews

Returns the queue entries that still need a review, newest pull request first.
In scalar context, returns how many there are.

=cut

sub pending_reviews ($config) {
    my $state_dir = path( $config->{state_dir} );
    my $queue     = $state_dir->child("queue");
    my @pending;
    for my $pr_dir ( grep -d, $queue->exists ? $queue->children : () ) {
        for my $sha_dir ( $pr_dir->children ) {
            next if not $sha_dir->child("pr.json")->exists;
            my $dir  = $state_dir->child( reviews => $pr_dir->basename, $sha_dir->basename );
            my $meta = read_json( $dir->child("meta.json"), {} );
            next
              if $dir->child("review.json")->exists
              or ( $meta->{attempts} // 0 ) >= $config->{review_attempts};
            push @pending, { queue_dir => $sha_dir, dir => $dir, number => $pr_dir->basename };
        }
    }
    @pending = sort { $b->{number} <=> $a->{number} } @pending;
    return @pending;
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

Reviews one pending pull request and returns its C<meta.json> data.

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
        write_json( $dir->child("review.json"), too_large_review( $config, $pull ) );
        $meta->@{qw( status reviewed_at )} = ( "too_large", now_iso() );
        write_json( $dir->child("meta.json"), $meta );
        return $meta;
    }

    my $blead = read_json( path( $config->{state_dir} )->child("blead.json"), {} );
    $meta->{blead_sha}           = $blead->{sha};
    $meta->{claude_code_version} = claude_code_version();
    $meta->{status}              = "running";
    write_json( $dir->child("meta.json"), $meta );
    $dir->child("pr.md")->spew_utf8( pr_markdown($pull) );
    $queue_dir->child("pr.diff")->copy( $dir->child("pr.diff") );
    my $output = $dir->child("claude.json");
    my $exit   = run_in_dir(
        $dir, $output,
        "timeout",
        $config->{review_timeout},
        "claude", "-p",
        fill_prompt(
            $config->{prompt},
            checkout_dir => $config->{checkout_dir},
            blead_sha    => $blead->{sha} // "unknown"
        ),
        "--model"         => $config->{model},
        "--output-format" => "json",
        "--settings"      => $config->{claude_settings},
    );
    record_result( $dir, $meta, $exit, $output );
    write_json( $dir->child("meta.json"), $meta );
    return $meta;
}

sub too_large_review ( $config, $pull ) {
    my $omitted = ( $pull->{omitted_files} // [] )->@*;
    my $without = $omitted ? " even without $omitted files from CPAN or generated," : "";
    return {
        summary => defined $pull->{diff_bytes}
        ? "Not reviewed:$without the diff has $pull->{diff_bytes} bytes,"
          . " more than the limit of $config->{max_diff_bytes}."
        : "Not reviewed: the diff is too large for GitHub to send.",
        verdict  => "",
        findings => [],
    };
}

sub fill_prompt ( $file, %values )    #
{ path($file)->slurp_utf8 =~ s/\{\{(\w+)\}\}/$values{$1} \/\/ ""/ger }

sub record_result ( $dir, $meta, $exit, $output ) {
    my $result = {};
    try { $result = decode_json( $output->slurp_raw ) }
    catch ($error) { $meta->{error} = "unreadable Claude Code output: $error" }
    $meta->{exit_code}          = $exit;
    $meta->{cost_usd}           = $result->{total_cost_usd};
    $meta->{permission_denials} = $result->{permission_denials} // [];
    $meta->{model_id}           = main_model( $result->{modelUsage} // {} );
    $meta->{status}             = "failed";
    return if $exit or $result->{is_error} or not length( $result->{result} // "" );
    my ( $review, $error ) = parse_review( $result->{result} );
    if ($error) { $meta->{error} = $error; return }
    write_json( $dir->child("review.json"), $review );
    $meta->@{qw( status reviewed_at )} = ( "reviewed", now_iso() );
    delete $meta->{error};
    return;
}

=head2 parse_review

    my ( $review, $error ) = parse_review($text);

Takes the JSON object out of Claude's answer, even if it is wrapped in a code
fence, and checks its shape: C<summary> and C<verdict> strings and a
C<findings> list of objects with a known C<category> and C<severity>, a C<text>
string and an optional boolean C<checked>. Returns the cleaned-up review, or
undef and an error message.

=cut

sub parse_review ($text) {
    my ( $data, $error ) = json_answer($text);
    return ( undef, $error ) if $error;
    for my $key (qw( summary verdict )) {
        return ( undef, "$key is not a string" ) if ref( $data->{$key} // [] );
    }
    return ( undef, "findings is not a list" ) if ref $data->{findings} ne "ARRAY";
    my @findings;
    for my $finding ( $data->{findings}->@* ) {
        return ( undef, "a finding is not an object" ) if ref $finding ne "HASH";
        my ( $category, $severity, $text ) = $finding->@{qw( category severity text )};
        return ( undef, "unknown category" )             if not $categories{ $category // "" };
        return ( undef, "unknown severity" )             if not $severities{ $severity // "" };
        return ( undef, "finding text is not a string" ) if ref( $text                 // [] );
        push @findings,
          {
            category => $category,
            severity => $severity,
            text     => $text,
            checked  => $finding->{checked} ? 1 : 0
          };
    }
    return { summary => $data->{summary}, verdict => $data->{verdict}, findings => \@findings };
}

=head2 json_answer

    my ( $data, $error ) = json_answer($text);

Takes the JSON object out of Claude's answer, even if it is wrapped in a code
fence, and decodes it. Returns the object, or undef and an error message.

=cut

sub json_answer ($text) {
    my ($json) = $text =~ /(\{.*\})/s;
    return ( undef, "no JSON object in the answer" ) if not $json;
    my $data;
    try { $data = Cpanel::JSON::XS->new->decode($json) }
    catch ($error) { return ( undef, "answer is not valid JSON: $error" ) }
    return ( undef, "answer is not a JSON object" ) if ref $data ne "HASH";
    return $data;
}

sub claude_code_version () {
    return "" unless    #
      open my $output, "-|", "claude", "--version";
    my ($version) = ( <$output> // "" ) =~ /\A(\d\S*)/;
    return $version // "";
}

=head2 main_model

Returns the id of the model that wrote most of the output, from Claude Code's
C<modelUsage>, because Claude Code also uses smaller models for side tasks.

=cut

sub main_model ($usage) {
    my ($main) =
      sort { ( $usage->{$b}{outputTokens} // 0 ) <=> ( $usage->{$a}{outputTokens} // 0 ) }
      keys $usage->%*;
    return $main;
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

Returns the pull request's metadata, commits, description and discussion as
the Markdown file Claude reads.

=cut

sub pr_markdown ($pull) {
    my $commits    = join "", map "### Commit $_->{sha}\n\n$_->{message}\n\n", $pull->{commits}->@*;
    my $discussion = join "", map discussion_entry($_), ( $pull->{discussion} // [] )->@*;
    $discussion ||= "No comments or reviews yet.\n\n";
    my $name = $pull->{author_name} ? " ($pull->{author_name})" : "";
    return <<~"END";
    # Pull request #$pull->{number}: $pull->{title}

    - Author: $pull->{author}$name (GitHub author association: $pull->{author_association})
    - URL: $pull->{url}
    - Base commit: $pull->{base_sha}
    - Head commit: $pull->{head_sha}
    - Size: +${\ ( $pull->{additions} // "?" ) } / -${\ ( $pull->{deletions} // "?" ) }, ${\ ( $pull->{changed_files} // "?" ) } files

    ${\ omitted_files_section($pull) }## Commits, oldest first

    $commits## Description by the author

    $pull->{body}

    ## Discussion, oldest first

    $discussion
    END
}

sub omitted_files_section ($pull) {
    my @omitted = ( $pull->{omitted_files} // [] )->@*;
    return "" if not @omitted;
    return
        "## Files left out of pr.diff\n\n"
      . "The whole diff is too large, so pr.diff leaves out these files. Don't review them,"
      . " and don't report them as missing.\n\n"
      . join( "", map "- $_->{path} ($_->{reason})\n", @omitted ) . "\n";
}

sub discussion_entry ($entry) {
    my $where = $entry->{path}  ? " on $entry->{path} line " . ( $entry->{line} // "?" ) : "";
    my $state = $entry->{state} ? " ($entry->{state})"                                   : "";
    return "### $entry->{kind}$state by $entry->{author}$where, $entry->{created_at}\n\n"    #
      . "$entry->{body}\n\n";
}

1;
