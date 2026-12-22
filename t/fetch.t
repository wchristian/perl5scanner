use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use FakeGitHub;
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Fetch qw( fetch_pulls issue_references );

sub config_in ( $dir, %overrides ) {
    my $file = $dir->child("config.json");
    write_json( $file, { state_dir => "$dir", %overrides } );
    return load_config($file);
}

sub queued_numbers (@entries) { [ map $_->{number}, @entries ] }

subtest "queues open pulls, drafts included, newest first" => sub {
    my $dir = tempdir;
    my $github =
      FakeGitHub->new( pulls => [ map FakeGitHub::fake_pull( number => $_ ), 10, 12, 11 ] );
    $github->pulls->[2]{draft} = 1;
    my @queued = fetch_pulls( github => $github, config => config_in($dir) );
    is queued_numbers(@queued), [ 12, 11, 10 ];
    ok $dir->child(qw( queue 12 head12 pr.diff ))->exists, "diff saved";
    is read_json( $dir->child(qw( queue 12 head12 pr.json )) )->{commits},
      [ { sha => "c12", message => "Fix 12" } ], "commits saved";
    is read_json( $dir->child(qw( queue 11 head11 pr.json )) )->{draft}, 1, "drafts are marked";
    is [ read_json( $dir->child("prs.json") )->{11}->@{qw( state draft )} ], [ "open", 1 ],
      "in prs.json too";
};

subtest "queues a pull request again after a push, but not after comments" => sub {
    my $dir    = tempdir;
    my $config = config_in($dir);
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 5 ) ] );
    fetch_pulls( github => $github, config => $config );
    $github->comment->{5} =
      [ { user => { login => "k" }, created_at => "2026-12-05", body => "Hm" } ];
    is [ fetch_pulls( github => $github, config => $config ) ], [], "nothing new after a comment";
    $github->pulls->[0]{head}{sha} = "newhead";
    my ($entry) = fetch_pulls( github => $github, config => $config );
    is [ $entry->@{qw( head_sha same_diff_as )} ], [ "newhead", undef ];
};

sub reviewed_pull ( $dir, $diff ) {
    my $github =
      FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 5 ) ], diffs => { 5 => $diff } );
    fetch_pulls( github => $github, config => config_in($dir) );
    $dir->child(qw( reviews 5 head5 review.json ))->touchpath;
    write_json( $dir->child(qw( reviews 5 head5 meta.json )),
        { reviewed_at => "2026-12-05T00:00:00Z" } );
    return $github;
}

my $reviewed_diff =
  "diff --git a/x b/x\nindex 1111..2222 100644\n\@\@ -10,2 +10,3 \@\@ sub x {\n+y\n";

subtest "marks a new head as unchanged when only blob hashes and line numbers differ" => sub {
    my $dir    = tempdir;
    my $github = reviewed_pull( $dir, $reviewed_diff );
    $github->pulls->[0]{head}{sha} = "rebased";
    $github->diffs->{5} =
      "diff --git a/x b/x\nindex 3333..4444 100644\n\@\@ -20,2 +20,3 \@\@ sub z {\n+y\n";
    my ($entry) = fetch_pulls( github => $github, config => config_in($dir) );
    is $entry->{same_diff_as}, "head5";
};

subtest "reviews a new head whose changes differ" => sub {
    my $dir    = tempdir;
    my $github = reviewed_pull( $dir, $reviewed_diff );
    $github->pulls->[0]{head}{sha} = "changed";
    $github->diffs->{5} = "$reviewed_diff+z\n";
    my ($entry) = fetch_pulls( github => $github, config => config_in($dir) );
    is $entry->{same_diff_as}, undef;
};

subtest "unchanged heads don't count against the cap" => sub {
    my $dir    = tempdir;
    my $github = reviewed_pull( $dir, $reviewed_diff );
    $github->pulls->[0]{head}{sha} = "rebased";
    push $github->pulls->@*, FakeGitHub::fake_pull( number => 4 );
    my $config = config_in( $dir, max_new_per_run => 1 );
    is queued_numbers( fetch_pulls( github => $github, config => $config ) ), [ 5, 4 ];
};

subtest "records each open pull request's head and when fetch first saw it" => sub {
    my $dir    = tempdir;
    my $config = config_in($dir);
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 5 ) ] );
    write_json( $dir->child("prs.json"),
        { 5 => { head_sha => "head5", head_seen_at => "2026-12-01T00:00:00Z" } } );
    fetch_pulls( github => $github, config => $config );
    is [ read_json( $dir->child("prs.json") )->{5}->@{qw( head_sha head_seen_at )} ],
      [ "head5", "2026-12-01T00:00:00Z" ], "the time stays while the head does";
    $github->pulls->[0]{head}{sha} = "newhead";
    fetch_pulls( github => $github, config => $config );
    my $pull = read_json( $dir->child("prs.json") )->{5};
    is $pull->{head_sha}, "newhead";
    ok +( $pull->{head_seen_at} // "" ) gt "2026-12-01T00:00:00Z",
      "a new head gets the time of the fetch";
};

subtest "records merge conflicts, keeping the last known state while GitHub works it out" => sub {
    my $dir    = tempdir;
    my $config = config_in($dir);
    my $github = FakeGitHub->new(
        pulls     => [ FakeGitHub::fake_pull( number => 5 ) ],
        mergeable => { 5 => "CONFLICTING" }
    );
    fetch_pulls( github => $github, config => $config );
    is read_json( $dir->child("prs.json") )->{5}{mergeable}, "CONFLICTING";
    $github->mergeable->{5} = "UNKNOWN";
    fetch_pulls( github => $github, config => $config );
    is read_json( $dir->child("prs.json") )->{5}{mergeable}, "CONFLICTING", "kept while unknown";
    $github->mergeable->{5} = "MERGEABLE";
    fetch_pulls( github => $github, config => $config );
    is read_json( $dir->child("prs.json") )->{5}{mergeable}, "MERGEABLE", "updated once known";
};

subtest "records GitHub's review decision and who approved or requested changes" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        pulls         => [ FakeGitHub::fake_pull( number => 5 ) ],
        review_states => {
            5 => {
                review_decision      => "CHANGES_REQUESTED",
                approved_by          => ["tonycoz"],
                changes_requested_by => ["khwilliamson"],
            },
        },
    );
    fetch_pulls( github => $github, config => config_in($dir) );
    is read_json( $dir->child("prs.json") )->{5}, hash {
        field review_decision      => "CHANGES_REQUESTED";
        field approved_by          => ["tonycoz"];
        field changes_requested_by => ["khwilliamson"];
        etc;
    };
};

subtest "saves size, author name and the whole discussion, oldest first" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        pulls   => [ FakeGitHub::fake_pull( number => 6 ) ],
        names   => { author6 => "Ann Author" },
        comment => {
            6 =>
              [ { user => { login => "k" }, created_at => "2026-12-05", body => "Later remark" } ]
        },
        review_comment => {
            6 => [
                {
                    user       => { login => "r" },
                    created_at => "2026-12-03",
                    body       => "This line",
                    path       => "sv.c",
                    line       => 12,
                },
            ]
        },
        review => {
            6 => [
                {
                    user         => { login => "r" },
                    submitted_at => "2026-12-04",
                    body         => "",
                    state        => "APPROVED"
                },
                {
                    user         => { login => "s" },
                    submitted_at => "2026-12-04",
                    body         => "",
                    state        => "COMMENTED"
                },
            ]
        },
    );
    fetch_pulls( github => $github, config => config_in($dir) );
    my $entry = read_json( $dir->child(qw( queue 6 head6 pr.json )) );
    is [ $entry->@{qw( author_name additions deletions changed_files )} ],
      [ "Ann Author", 3, 1, 1 ];
    is [ map "$_->{kind}/$_->{author}", $entry->{discussion}->@* ],
      [ "comment on a diff line/r", "review/r", "comment/k" ],
      "empty COMMENTED reviews are left out";
    is $entry->{discussion}[0]{path},                          "sv.c";
    is read_json( $dir->child("prs.json") )->{6}{author_name}, "Ann Author";
};

subtest "caps waiting entries per run" => sub {
    my $dir    = tempdir;
    my $config = config_in( $dir, max_new_per_run => 2 );
    my $github = FakeGitHub->new( pulls => [ map FakeGitHub::fake_pull( number => $_ ), 1 .. 4 ] );
    is queued_numbers( fetch_pulls( github => $github, config => $config ) ), [ 4, 3 ];
    is [ fetch_pulls( github => $github, config => $config ) ], [],
      "nothing while two are still waiting for review";
};

subtest "queues a push to a reviewed pull request also while the queue is full" => sub {
    my $dir    = tempdir;
    my $github = reviewed_pull( $dir, $reviewed_diff );
    my $config = config_in( $dir, max_new_per_run => 1 );
    push $github->pulls->@*, FakeGitHub::fake_pull( number => 4 );
    fetch_pulls( github => $github, config => $config );
    $github->pulls->[0]{head}{sha} = "changed";
    $github->diffs->{5} = "$reviewed_diff+z\n";
    push $github->pulls->@*, FakeGitHub::fake_pull( number => 6 );
    is queued_numbers( fetch_pulls( github => $github, config => $config ) ), [5],
      "but not the new pull request";
};

my @omitted = ( { path => "cpan/X.pm", reason => "maintained upstream on CPAN" } );

subtest "makes large diffs from git, without the files it leaves out" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        pulls => [ FakeGitHub::fake_pull( number => 7 ) ],
        diffs => { 7 => "x" x 50 }
    );
    my @asked;
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::filtered_diff = sub ( $config, @shas ) {
        @asked = @shas;
        return ( "small", [@omitted] );
    };
    my ($entry) =
      fetch_pulls( github => $github, config => config_in( $dir, max_diff_bytes => 10 ) );
    is \@asked, [qw( base7 head7 )], "from the base to the head commit";
    is [ $entry->@{qw( too_large diff_bytes omitted_files )} ], [ 0, 5, \@omitted ];
    is $dir->child(qw( queue 7 head7 pr.diff ))->slurp_utf8,    "small";
};

subtest "marks diffs too large even without the files git leaves out" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        pulls => [ FakeGitHub::fake_pull( number => 7 ) ],
        diffs => { 7 => undef }
    );
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::filtered_diff = sub (@) { ( "y" x 20, [@omitted] ) };
    my ($entry) =
      fetch_pulls( github => $github, config => config_in( $dir, max_diff_bytes => 10 ) );
    is [ $entry->@{qw( too_large diff_bytes omitted_files )} ], [ 1, 20, \@omitted ];
    ok !$dir->child(qw( queue 7 head7 pr.diff ))->exists;
};

subtest "marks diffs too large if git fails" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        pulls => [ FakeGitHub::fake_pull( number => 7 ) ],
        diffs => { 7 => undef }
    );
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::filtered_diff = sub (@) { die "git fetch failed\n" };
    my $entry;
    like warning { ($entry) = fetch_pulls( github => $github, config => config_in($dir) ) },
      qr/can't make a filtered diff for #7: git fetch failed/;
    is [ $entry->@{qw( too_large diff_bytes omitted_files )} ], [ 1, undef, [] ];
    ok !$dir->child(qw( queue 7 head7 pr.diff ))->exists;
};

sub two_commit_pull ($number) {
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => $number ) ] );
    $github->commit_count->{$number} = 2;
    return $github;
}

subtest "saves each commit's own diff for pull requests with several commits" => sub {
    my $dir    = tempdir;
    my $github = two_commit_pull(7);
    my @asked;
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::commit_diffs = sub ( $config, @shas ) {
        @asked = @shas;
        return "### Commit c7: one\n";
    };
    fetch_pulls( github => $github, config => config_in($dir) );
    is \@asked, [qw( base7 head7 )], "from the base to the head commit";
    is $dir->child(qw( queue 7 head7 commits.diff ))->slurp_utf8, "### Commit c7: one\n";
};

subtest "saves no commit diffs for a single commit" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 7 ) ] );
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::commit_diffs = sub (@) { die "not asked\n" };
    fetch_pulls( github => $github, config => config_in($dir) );
    ok !$dir->child(qw( queue 7 head7 commits.diff ))->exists, "pr.diff already shows it";
};

subtest "saves no commit diffs that are too large" => sub {
    my $dir    = tempdir;
    my $github = two_commit_pull(7);
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::commit_diffs = sub (@) { "z" x 200 };
    fetch_pulls( github => $github, config => config_in( $dir, max_diff_bytes => 100 ) );
    ok $dir->child(qw( queue 7 head7 pr.diff ))->exists;
    ok !$dir->child(qw( queue 7 head7 commits.diff ))->exists;
};

subtest "queues the pull request without commit diffs if git fails" => sub {
    my $dir    = tempdir;
    my $github = two_commit_pull(7);
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::commit_diffs = sub (@) { die "git fetch failed\n" };
    my $entry;
    like warning { ($entry) = fetch_pulls( github => $github, config => config_in($dir) ) },
      qr/can't make the commit diffs for #7: git fetch failed/;
    is $entry->{number}, 7;
    ok !$dir->child(qw( queue 7 head7 commits.diff ))->exists;
};

subtest "saves diffs byte for byte, also when they aren't ASCII or not even UTF-8" => sub {
    my $dir       = tempdir;
    my $github    = two_commit_pull(7);
    my $utf8_diff = $github->diffs->{7} = "+Dagfinn Ilmari Manns\xC3\xA5ker\n";
    my $latin1    = "+Manns\xE5ker\n";
    no warnings 'redefine';
    local *Perl5Scanner::Fetch::commit_diffs = sub (@) { $latin1 };
    fetch_pulls( github => $github, config => config_in($dir) );
    is $dir->child(qw( queue 7 head7 pr.diff ))->slurp_raw,      $utf8_diff;
    is $dir->child(qw( queue 7 head7 commits.diff ))->slurp_raw, $latin1;
};

subtest "updates the state of pulls that are no longer open" => sub {
    my $dir    = tempdir;
    my $config = config_in($dir);
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 8 ) ] );
    fetch_pulls( github => $github, config => $config );
    $github->pulls->[0]{state} = "closed";
    $github->closed->{8} =
      FakeGitHub::fake_pull( number => 8, state => "closed", merged_at => "2026-12-03T00:00:00Z" );
    fetch_pulls( github => $github, config => $config );
    is read_json( $dir->child("prs.json") )->{8}{state}, "merged";
};

sub fake_issue ($number) {
    return {
        number        => $number,
        title         => "Issue $number",
        url           => "https://github.com/Perl/perl5/issues/$number",
        state         => "open",
        author        => "reporter",
        created_at    => "2026-11-01T00:00:00Z",
        body          => "Report $number",
        comment_count => 0,
        comments      => [],
    };
}

sub pull_with_issues ( $body, @issue_numbers ) {
    return FakeGitHub->new(
        pulls         => [ FakeGitHub::fake_pull( number => 7, body => $body ) ],
        issue_threads => { map +( $_ => fake_issue($_) ), @issue_numbers },
    );
}

sub saved_issues ( $github, %config ) {
    my $dir = tempdir;
    my ($entry) = fetch_pulls( github => $github, config => config_in( $dir, %config ) );
    return [ map [ $_->@{qw( number relation )} ], $entry->{issues}->@* ];
}

subtest "fetch saves the issues a pull request fixes, then those it mentions" => sub {
    my $github = pull_with_issues( "Fixes GH #2001. See GH #2003.\n<!-- Use GH #12345 -->\n",
        2001 .. 2003, 12345 );
    $github->closing->{7} = [2002];
    is saved_issues($github),
      [ [ 2002, "fixes" ], [ 2001, "fixes" ], [ 2003, "mentions" ] ],
      "GitHub's links first, and nothing from HTML comments, such as the pull request template";
};

subtest "fetch saves the issues' reports and comments" => sub {
    my $dir    = tempdir;
    my $github = pull_with_issues( "Fixes GH #2001.", 2001 );
    fetch_pulls( github => $github, config => config_in($dir) );
    is read_json( $dir->child(qw( queue 7 head7 pr.json )) )->{issues},
      [ { fake_issue(2001)->%*, relation => "fixes" } ];
};

subtest "fetch finds issues in commit messages too" => sub {
    my $github = pull_with_issues( "No issue here.", 2001 );
    no warnings 'redefine';
    local *FakeGitHub::pull_commits =
      sub (@) { +{ sha => "c7", commit => { message => "Fix it\n\nFixes GH #2001" } } };
    is saved_issues($github), [ [ 2001, "fixes" ] ];
};

subtest "fetch leaves out pull requests and the pull request itself" => sub {
    my $github = pull_with_issues( "Fixes #7777 and GH #7. Split from #2004.", 7 );
    is saved_issues($github), [];
};

subtest "fetch saves at most max_linked_issues issues" => sub {
    my $github = pull_with_issues( "GH #2001, GH #2002, GH #2003", 2001 .. 2003 );
    is saved_issues( $github, max_linked_issues => 2 ),
      [ [ 2001, "mentions" ], [ 2002, "mentions" ] ];
};

subtest "fetch queues a pull request without issues when GitHub fails to send them" => sub {
    my $github = pull_with_issues( "Fixes GH #2001.", 2001 );
    $github->issues_fail(1);
    my @issues;
    like warning { @issues = saved_issues($github)->@* }, qr/can't fetch the issues of #7: GitHub/;
    is \@issues, [];
};

sub references ($text) { +{ issue_references( "Perl/perl5", $text ) } }

subtest "issue_references finds the issues that a text says it fixes" => sub {
    is references("Fixes GH #19790, GH #16865 and #20001")->{fixes}, [ 19790, 16865, 20001 ];
    is references("This fixes GH Issue #20233")->{fixes},            [20233];
    is references("Fixes: [GH #13237]")->{fixes},                    [13237];
    is references("Fixes part of #21877")->{fixes},                  [21877];
    is references("Closes https://github.com/Perl/perl5/issues/22653")->{fixes}, [22653];
    is references("Resolved GH #77")->{fixes},                                   [77];
};

subtest "issue_references counts every reference as a mention" => sub {
    is references("This is GH #21755. Refs #24712. Fixes GH #9972")->{mentions},
      [ 21755, 24712, 9972 ];
    is references("See issue #77 and https://github.com/Perl/perl5/issues/88")->{mentions},
      [ 77, 88 ];
};

subtest "issue_references skips tickets of the old RT tracker, whose numbers differ" => sub {
    is references("Fixes [perl #107726]. See RT #8013 and rt.perl.org#12345."),
      { fixes => [], mentions => [] };
};

subtest "issue_references skips short plain numbers, which are usually test numbers" => sub {
    is references("Fixes #12 in t/op/x.t, and test #345."), { fixes => [], mentions => [] };
};

done_testing;
