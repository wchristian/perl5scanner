package Perl5Scanner::Review;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use Cpanel::JSON::XS qw( decode_json encode_json );
use Encode 'encode_utf8';
use Path::Tiny 'path';
use List::Util 'max';
use POSIX ();
use Perl5Scanner::Files qw( read_json write_json now_iso iso_time iso_epoch );

our @EXPORT_OK =
  qw( pending_reviews review_capacity review_entry pr_markdown issues_markdown parse_review
  fill_prompt claude_command run_settings checkout_values review_schema run_in_dir main_model
  %categories %finding_fields );

=head1 NAME

Perl5Scanner::Review - run Claude Code on queued pull requests

=head1 SYNOPSIS

    my @pending = pending_reviews($config);
    review_entry( $config, $_ ) for @pending;

Each review happens in C<reviews/E<lt>numberE<gt>/E<lt>shaE<gt>/> under the state
directory, which holds only C<pr.md> (metadata, commits, description and
discussion), C<pr.diff>, for pull requests with several commits their own diffs
in C<commits.diff>, and for pull requests that refer to issues those issues in
C<issues.md> (see L</issues_markdown>). Claude Code runs there with the settings
file from the configuration, which allows nothing but reading files in that
directory and in the blead checkout, and running read-only git commands on the
checkout through F<bin/git-mcp> (see L<Perl5Scanner::Review::GitTool>). Claude
Code makes sure
that its answer fits a JSON schema; L</parse_review> checks it again, and it
becomes C<review.json>. C<meta.json>
records attempts, status, cost, permission denials and the blead commit, and
C<claude.json> the raw output. C<review_twice> in C<meta.json> asks for a second
review (see L<Perl5Scanner::Review::Second>).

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

our %finding_fields = (
    category => { type => "string", enum => [ sort keys %categories ] },
    severity => { type => "string", enum => [ sort keys %severities ] },
    checked  => { type => "boolean" },
    text     => { type => "string" },
);

=head2 pending_reviews

Returns the queue entries that still need a review. Pushes to pull requests that
already have a review come first, the one fetched longest ago first, because
until they are reviewed, the page shows an outdated review. New pull requests
follow, the newest first. In scalar context, returns how many there are. Only the
newest head of each pull request counts, and not even that one if its diff is
the same as that of a reviewed head (C<same_diff_as> in its C<pr.json>).

=cut

sub pending_reviews ($config) {
    my $state_dir = path( $config->{state_dir} );
    my $queue     = $state_dir->child("queue");
    my @pending;
    for my $pr_dir ( grep -d, $queue->exists ? $queue->children : () ) {
        next unless    #
          my $sha_dir = revision_to_review( grep $_->child("pr.json")->exists, $pr_dir->children );
        my $reviews = $state_dir->child( reviews => $pr_dir->basename );
        my $dir     = $reviews->child( $sha_dir->basename );
        my $meta    = read_json( $dir->child("meta.json"), {} );
        next
          if $dir->child("review.json")->exists
          or ( $meta->{attempts} // 0 ) >= $config->{review_attempts};
        push @pending,
          {
            queue_dir  => $sha_dir,
            dir        => $dir,
            number     => $pr_dir->basename,
            is_push    => ( has_review($reviews) ? 1 : 0 ),
            fetched_at => read_json( $sha_dir->child("pr.json") )->{fetched_at} // "",
          };
    }
    my @pushes = sort { $a->{fetched_at} cmp $b->{fetched_at} } grep $_->{is_push}, @pending;
    my @new    = sort { $b->{number}     <=> $a->{number} } grep !$_->{is_push}, @pending;
    @pending = ( @pushes, @new );
    return @pending;
}

# Reads pr.json only for pull requests with several heads, because this runs
# every few seconds while the pipeline works, and most have only one.
sub revision_to_review (@sha_dirs) {
    return $sha_dirs[0] if @sha_dirs < 2;
    my ($newest) = sort { $b->{fetched_at} cmp $a->{fetched_at} }
      map +{ dir => $_, read_json( $_->child("pr.json") )->%{qw( fetched_at same_diff_as )} },
      @sha_dirs;
    return $newest->{same_diff_as} ? undef : $newest->{dir};
}

sub has_review ($reviews)    #
{ $reviews->exists and grep $_->child("review.json")->exists, $reviews->children }

=head2 review_capacity

    my $capacity = review_capacity($config);

Counts the reviews started in the last 24 hours against C<max_reviews_per_day>.
Returns C<left>, how many more may start now, and C<next_slot_at>, when one
more than those becomes possible, because a counted start leaves the window;
undef if there are no counted starts. Also returns C<boost_left>, how many
reviews the C<review_boost> of the configuration still allows: C<extra> more
between C<from> and C<until>, which don't count against the limit. Reviews
marked C<redo> by F<deploy/redo-open> count against neither.

=cut

my $DAY = 24 * 60 * 60;

sub review_capacity ($config) {
    my $since  = iso_time( time - $DAY );
    my @metas  = map read_json($_), review_meta_files($config);
    my @starts = sort { $a cmp $b } grep $_ gt $since, map $_->{last_attempt_at} // "",
      grep !( $_->{boosted} or $_->{redo} ), @metas;
    my $over = @starts - $config->{max_reviews_per_day};
    my $next = $starts[ max( 0, $over ) ];
    return {
        left         => max( 0, -$over ),
        boost_left   => boost_left( $config->{review_boost}, @metas ),
        next_slot_at => $next && iso_time( iso_epoch($next) + $DAY )
    };
}

sub review_meta_files ($config) {
    my $reviews = path( $config->{state_dir} )->child("reviews");
    return if not $reviews->exists;
    return grep $_->exists, map $_->child("meta.json"), map $_->children, grep -d,
      $reviews->children;
}

sub boost_left ( $boost, @metas ) {
    my $now = now_iso();
    return 0 if not $boost or $now lt $boost->{from} or $now ge $boost->{until};
    my $used = grep +( $_->{boosted} and ( $_->{last_attempt_at} // "" ) ge $boost->{from} ),
      @metas;
    return max( 0, $boost->{extra} - $used );
}

=head2 review_entry

    my $meta = review_entry( $config, $pending, boosted => 1 );

Reviews one pending pull request and returns its C<meta.json> data. With
C<boosted>, the review uses the C<review_boost> (see L</review_capacity>).

=cut

sub review_entry ( $config, $pending, %options ) {
    my ( $queue_dir, $dir ) = $pending->@{qw( queue_dir dir )};
    my $pull = read_json( $queue_dir->child("pr.json") );
    $dir->mkpath;
    my $meta = read_json( $dir->child("meta.json"), {} );
    $meta->{attempts}++;
    $meta->{last_attempt_at} = now_iso();
    $meta->{boosted}         = $options{boosted} ? 1 : 0;

    if ( $pull->{too_large} ) {
        write_json( $dir->child("review.json"), too_large_review( $config, $pull ) );
        $meta->@{qw( status reviewed_at )} = ( "too_large", now_iso() );
        write_json( $dir->child("meta.json"), $meta );
        return $meta;
    }

    my %checkout = checkout_values($config);
    $meta->{blead_sha}    = $checkout{blead_sha};
    $meta->{status}       = "running";
    $meta->{review_twice} = 1;
    $meta->%*             = ( $meta->%*, run_settings($config) );
    write_json( $dir->child("meta.json"), $meta );
    $dir->child("pr.md")->spew_utf8( pr_markdown($pull) );
    $queue_dir->child("pr.diff")->copy( $dir->child("pr.diff") );
    my $commit_diffs = $queue_dir->child("commits.diff");
    $commit_diffs->copy( $dir->child("commits.diff") ) if $commit_diffs->exists;
    $dir->child("issues.md")->spew_utf8( issues_markdown( $pull, $config->{max_issue_chars} ) )
      if ( $pull->{issues} // [] )->@*;
    my $output = $dir->child("claude.json");
    my $prompt = fill_prompt( $config->{prompt}, %checkout );
    my $exit   = run_in_dir( $dir, $output, claude_command( $config, $prompt, review_schema() ) );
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

=head2 checkout_values

    my %values = checkout_values($config);

Returns what the prompts say about the blead checkout, C<checkout_dir> and
C<blead_sha>, for L</fill_prompt>.

=cut

sub checkout_values ($config) {
    my $blead = read_json( path( $config->{state_dir} )->child("blead.json"), {} );
    return ( checkout_dir => $config->{checkout_dir}, blead_sha => $blead->{sha} );
}

=head2 run_settings

    $record->%* = ( $record->%*, run_settings($config) );

Returns what a run is started with, for its record: C<model> and C<effort> from
the configuration, C<claude_code_version>, and C<code_commit>, the commit of
perl5scanner in C<code_dir>, which has the prompts, the settings file and the
answer schemas. The model that then did most of the work is recorded as
C<model_id> (see L</main_model>). Claude Code's answer doesn't name the effort.

=cut

sub run_settings ($config) {
    return (
        $config->%{qw( model effort )},
        claude_code_version => claude_code_version(),
        code_commit         => code_commit( $config->{code_dir} ),
    );
}

sub claude_code_version () {
    return "" unless    #
      open my $output, "-|", "claude", "--version";
    my ($version) = ( <$output> // "" ) =~ /\A(\d\S*)/;
    return $version // "";
}

# Names the directory as safe, because it belongs to root, and git otherwise
# refuses to read a repository of another user.
sub code_commit ($dir) {
    return "" unless    #
      open my $git, "-|", "git", "-c", "safe.directory=$dir", "-C", $dir, "rev-parse", "HEAD";
    chomp( my $commit = <$git> // "" );
    return $commit;
}

=head2 fill_prompt

    my $prompt = fill_prompt( $config->{prompt}, checkout_values($config) );

Returns the text of a prompt file with the values in place of its C<{{name}}>
placeholders, or C<unknown> where there is none.

=cut

sub fill_prompt ( $file, %values )    #
{ path($file)->slurp_utf8 =~ s/\{\{(\w+)\}\}/$values{$1} \/\/ "unknown"/ger }

=head2 claude_command

    my $exit = run_in_dir( $dir, $output, claude_command( $config, $prompt, $schema ) );

Returns the command that has Claude Code answer the prompt in the shape of the
given JSON schema, with the model, effort, settings and time limit from the
configuration.

=cut

sub claude_command ( $config, $prompt, $schema ) {
    return (
        "timeout", $config->{review_timeout}, "claude", "-p", encode_utf8($prompt),
        "--model"         => $config->{model},
        "--effort"        => $config->{effort},
        "--output-format" => "json",
        "--settings"      => $config->{claude_settings},
        "--mcp-config"    => $config->{claude_mcp_config},
        "--json-schema"   => encode_json($schema),
        "--strict-mcp-config",
    );
}

=head2 review_schema

    my $schema = review_schema(%entry_fields);

Returns the JSON schema of a review: C<summary>, C<verdict> and a list of
C<findings> with the given fields, by default those in C<%finding_fields>.

=cut

sub review_schema (%fields) {
    %fields = %finding_fields if not %fields;
    my %finding = (
        type       => "object",
        required   => [ sort keys %fields ],
        properties => \%fields,
    );
    return {
        type       => "object",
        required   => [qw( summary verdict findings )],
        properties => {
            summary  => { type => "string" },
            verdict  => { type => "string" },
            findings => { type => "array", items => \%finding },
        },
    };
}

sub record_result ( $dir, $meta, $exit, $output ) {
    my $result = {};
    try { $result = decode_json( $output->slurp_raw ) }
    catch ($error) { $meta->{error} = "unreadable Claude Code output: $error" }
    $meta->{exit_code}          = $exit;
    $meta->{cost_usd}           = $result->{total_cost_usd};
    $meta->{permission_denials} = $result->{permission_denials} // [];
    $meta->{model_id}           = main_model( $result->{modelUsage} // {} );
    $meta->{status}             = "failed";
    return if $exit or $result->{is_error};
    my ( $review, $error ) = parse_review( $result->{structured_output} );
    if ($error) { $meta->{error} = $error; return }
    write_json( $dir->child("review.json"), $review );
    $meta->@{qw( status reviewed_at )} = ( "reviewed", now_iso() );
    delete $meta->{error};
    return;
}

=head2 parse_review

    my ( $review, $error ) = parse_review( $result->{structured_output} );

Checks the shape of Claude's decoded answer: C<summary> and C<verdict> strings
and a C<findings> list of objects with a known C<category> and C<severity>, a
C<text> string and an optional boolean C<checked>. Returns the cleaned-up
review, or undef and an error message.

=cut

sub parse_review ($data) {
    return ( undef, "no structured answer" ) if ref $data ne "HASH";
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

    my $draft = $pull->{draft} ? "- Draft: the author has not marked it as ready for review\n" : "";
    return <<~"END";
    # Pull request #$pull->{number}: $pull->{title}

    - Author: $pull->{author}$name (GitHub author association: $pull->{author_association})
    ${draft}- URL: $pull->{url}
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

=head2 issues_markdown

    my $markdown = issues_markdown( $pull, $config->{max_issue_chars} );

Returns the issues that the pull request fixes or mentions, each with its report
and comments, as the Markdown file Claude reads. Of a thread longer than the
given number of characters, it keeps the report and as many of the first and the
newest comments as fit, and says how many it leaves out in between.

=cut

sub issues_markdown ( $pull, $max_chars ) {
    return "# Issues linked to pull request #$pull->{number}\n\n" . join "",
      map issue_section( $_, $max_chars ), $pull->{issues}->@*;
}

my %relations = (
    fixes    => "the pull request says that it fixes this issue",
    mentions => "the pull request mentions this issue",
);

sub issue_section ( $issue, $max_chars ) {
    return <<~"END" . issue_thread( $issue, $max_chars );
    ## Issue #$issue->{number}: $issue->{title}

    - Relation: $relations{ $issue->{relation} }
    - State: $issue->{state}
    - URL: $issue->{url}

    END
}

sub issue_thread ( $issue, $max_chars ) {
    my $report = issue_post( "Report", $issue );
    $report = substr( $report, 0, $max_chars ) . "\n\n[The rest of the report is left out.]\n\n"
      if length $report > $max_chars;
    my ( $thread, $position ) = ( $report, 0 );
    for my $comment ( fitting_comments( $max_chars - length $report, $issue->{comments}->@* ) ) {
        $thread .=
          left_out( $comment->{position} - $position - 1 ) . issue_post( "Comment", $comment );
        $position = $comment->{position};
    }
    return $thread . left_out( $issue->{comment_count} - $position );
}

# Takes comments from the start and the end of the thread in turn, because the
# first ones often narrow the problem down, and the newest ones say where it stands.
sub fitting_comments ( $max_chars, @comments ) {
    my ( @first, @last );
    while (@comments) {
        my $from_start = @first <= @last;
        my $length     = length issue_post( "Comment", $from_start ? $comments[0] : $comments[-1] );
        last if $length > $max_chars;
        $max_chars -= $length;
        if ($from_start) { push @first, shift @comments }
        else             { unshift @last, pop @comments }
    }
    return @first, @last;
}

sub issue_post ( $kind, $post )    #
{ "### $kind by $post->{author}, $post->{created_at}\n\n$post->{body}\n\n" }

sub left_out ($count) {
    return ""                                  if $count < 1;
    return "[1 comment is left out here.]\n\n" if $count == 1;
    return "[$count comments are left out here.]\n\n";
}

sub discussion_entry ($entry) {
    my $where = $entry->{path}  ? " on $entry->{path} line " . ( $entry->{line} // "?" ) : "";
    my $state = $entry->{state} ? " ($entry->{state})"                                   : "";
    return "### $entry->{kind}$state by $entry->{author}$where, $entry->{created_at}\n\n"    #
      . "$entry->{body}\n\n";
}

1;
