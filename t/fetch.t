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

subtest "queues open non-draft pulls, newest first" => sub {
    my $dir = tempdir;
    my $github =
      FakeGitHub->new( pulls => [ map FakeGitHub::fake_pull( number => $_ ), 10, 12, 11 ] );
    $github->pulls->[2]{draft} = 1;
    my @queued = fetch_pulls( github => $github, config => config_in($dir) );
    is queued_numbers(@queued), [ 12, 10 ], "draft #11 is skipped";
    ok $dir->child(qw( queue 12 head12 pr.diff ))->exists, "diff saved";
    is read_json( $dir->child(qw( queue 12 head12 pr.json )) )->{commits},
      [ { sha => "c12", message => "Fix 12" } ], "commits saved";
    is read_json( $dir->child("prs.json") )->{11}{state}, "open", "drafts still listed in prs.json";
};

subtest "queues each pull request once, even after new pushes" => sub {
    my $dir    = tempdir;
    my $config = config_in($dir);
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 5 ) ] );
    fetch_pulls( github => $github, config => $config );
    is [ fetch_pulls( github => $github, config => $config ) ], [], "nothing new on the second run";
    $github->pulls->[0]{head}{sha} = "newhead";
    is [ fetch_pulls( github => $github, config => $config ) ], [], "a new head is not queued";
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
