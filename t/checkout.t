use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Checkout 'update_checkout';

my $upstream = tempdir;

sub git_in ( $dir, @args ) {
    die "git @args failed\n" if system "git", "-C", "$dir", @args;
    return;
}

sub commit_file ( $name, $content ) {
    $upstream->child($name)->spew_raw($content);
    git_in( $upstream, "add", $name );
    git_in( $upstream, "commit", "--quiet", "-m", $name );
    chomp( my $sha = `git -C $upstream rev-parse HEAD` );
    return $sha;
}

git_in( $upstream, "init",   "--quiet",    "--initial-branch", "blead" );
git_in( $upstream, "config", "user.name",  "t" );
git_in( $upstream, "config", "user.email", "t\@t" );
my $first = commit_file( "a.c", "one\n" );

my $parent = tempdir;
my $config = {
    checkout_dir    => $parent->child("perl5")->stringify,
    checkout_url    => "file://$upstream",
    checkout_branch => "blead",
};

subtest "clones the branch on the first run" => sub {
    is update_checkout($config),                   $first;
    is $parent->child(qw( perl5 a.c ))->slurp_raw, "one\n";
};

subtest "moves to the newest commit and drops local changes" => sub {
    my $second = commit_file( "a.c", "two\n" );
    $parent->child(qw( perl5 stray.txt ))->spew_raw("left behind\n");
    is update_checkout($config),                   $second;
    is $parent->child(qw( perl5 a.c ))->slurp_raw, "two\n";
    ok !$parent->child(qw( perl5 stray.txt ))->exists;
};

subtest "keeps the full history and the tags" => sub {
    git_in( $upstream, "tag", "v5.44.0", $first );
    commit_file( "a.c", "three\n" );
    update_checkout($config);
    my $checkout = $parent->child("perl5");
    is `git -C $checkout rev-list --count HEAD`,      "3\n";
    is `git -C $checkout describe --contains $first`, "v5.44.0\n";
};

subtest "gives a shallow checkout its history" => sub {
    my $shallow = $parent->child("shallow");
    git_in(
        $parent, "clone", "--quiet", "--depth", 1, "--branch", "blead",    #
        "file://$upstream", "$shallow"
    );
    update_checkout( { $config->%*, checkout_dir => "$shallow" } );
    ok !$shallow->child(qw( .git shallow ))->exists;
    is `git -C $shallow rev-list --count HEAD`, "3\n";
};

done_testing;
