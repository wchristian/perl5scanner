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

subtest "skips revisions already queued and queues new pushes" => sub {
    my $dir    = tempdir;
    my $config = config_in($dir);
    my $github = FakeGitHub->new( pulls => [ FakeGitHub::fake_pull( number => 5 ) ] );
    fetch_pulls( github => $github, config => $config );
    is [ fetch_pulls( github => $github, config => $config ) ], [], "nothing new on the second run";
    $github->pulls->[0]{head}{sha} = "newhead";
    is queued_numbers( fetch_pulls( github => $github, config => $config ) ), [5],
      "new head is queued";
};

subtest "caps new entries per run" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new( pulls => [ map FakeGitHub::fake_pull( number => $_ ), 1 .. 4 ] );
    is queued_numbers(
        fetch_pulls( github => $github, config => config_in( $dir, max_new_per_run => 2 ) ) ),
      [ 4, 3 ];
};

subtest "marks large diffs and doesn't save them" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        pulls => [ FakeGitHub::fake_pull( number => 7 ) ],
        diffs => { 7 => "x" x 50 }
    );
    my ($entry) =
      fetch_pulls( github => $github, config => config_in( $dir, max_diff_bytes => 10 ) );
    is $entry->{too_large}, 1;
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
