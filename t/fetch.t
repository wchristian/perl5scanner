use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use FakeGitHub;
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Fetch 'fetch_pulls';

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
    my $todo = todo "prs.json has no heads";
    is [ read_json( $dir->child("prs.json") )->{5}->@{qw( head_sha head_seen_at )} ],
      [ "head5", "2026-12-01T00:00:00Z" ], "the time stays while the head does";
    $github->pulls->[0]{head}{sha} = "newhead";
    fetch_pulls( github => $github, config => $config );
    my $pull = read_json( $dir->child("prs.json") )->{5};
    is $pull->{head_sha}, "newhead";
    ok +( $pull->{head_seen_at} // "" ) gt "2026-12-01T00:00:00Z",
      "a new head gets the time of the fetch";
    undef $todo;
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

done_testing;
