# Tests Perl5Scanner::Review::GitTool, which decides which git commands the reviewer may run, and runs them.
use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Review::GitTool qw( git_command run_git );

my $repo = tempdir;

sub git_in (@args) {
    die "git @args failed\n" if system "git", "-C", "$repo", @args;
    return;
}

sub refusal (@args) { ( git_command( "/blead", @args ) )[1] }

sub user_args (@args) { [ ( git_command( "/blead", @args ) )[0]->@[ -@args .. -1 ] ] }

subtest "allows listed subcommands with listed options" => sub {
    is user_args( "log", "--oneline", "-5", "--", "pp.c" ),
      [ "log", "--oneline", "-5", "--", "pp.c" ];
    is user_args( "show", "--stat", "--format=%H %s", "abc123" ),
      [ "show", "--stat", "--format=%H %s", "abc123" ];
    is user_args( "describe", "--contains", "cc8c9ac44e" ),
      [ "describe", "--contains", "cc8c9ac44e" ];
    is user_args( "blame", "-L10,20", "--", "sv.c" ), [ "blame", "-L10,20", "--", "sv.c" ];
    is user_args( "grep", "-n", "-e", "--output=x", "v5.40.0" ),
      [ "grep", "-n", "-e", "--output=x", "v5.40.0" ];
    is user_args( "log", "--grep=regress", "-S", "Perl_foo" ),
      [ "log", "--grep=regress", "-S", "Perl_foo" ];
};

subtest "runs git in the checkout without pager, system or global configuration" => sub {
    my ($command) = git_command( "/blead", "log" );
    is [ $command->@[ 0, 1 ] ], [ "git", "--no-pager" ];
    like "@$command", qr{-c safe\.directory=/blead .*-c core\.pager=cat .*-C /blead log\z};
};

subtest "only lists tags" => sub {
    my ($command) = git_command( "/blead", "tag", "--contains", "abc" );
    is [ $command->@[ -4 .. -1 ] ], [ "tag", "--list", "--contains", "abc" ];
};

subtest "refuses subcommands that aren't listed" => sub {
    like refusal("diff"),       qr/git diff is not allowed/;
    like refusal("config"),     qr/git config is not allowed/;
    like refusal("--output=x"), qr/is not allowed/;
    like refusal("-c"),         qr/is not allowed/;
    like refusal(),             qr/is not allowed/;
};

subtest "refuses options that write, read outside the repository or run programs" => sub {
    like refusal( "log", "--output=/tmp/x" ),
      qr/the option --output=\/tmp\/x is not allowed for git log/;
    like refusal( "log", "--outp=/tmp/x" ),               qr/--outp=\/tmp\/x is not allowed/;
    like refusal( "show", "--ext-diff" ),                 qr/--ext-diff is not allowed/;
    like refusal( "show", "--textconv" ),                 qr/--textconv is not allowed/;
    like refusal( "grep", "--no-index", "x" ),            qr/--no-index is not allowed/;
    like refusal( "grep", "-Ocat", "x" ),                 qr/-Ocat is not allowed/;
    like refusal( "grep", "-f", "/etc/passwd" ),          qr/-f is not allowed/;
    like refusal( "blame", "--contents", "/etc/passwd" ), qr/--contents is not allowed/;
    like refusal( "blame", "-S", "/etc/passwd" ),         qr/-S is not allowed/;
    like refusal( "log", "--pathspec-from-file=/etc/passwd" ),
      qr/--pathspec-from-file=\/etc\/passwd is not allowed/;
    like refusal( "log", "--show-signature" ), qr/--show-signature is not allowed/;
    like refusal( "grep", "-in", "x" ), qr/-in is not allowed/;
};

subtest "checks options after a value that isn't for -e" => sub {
    like refusal( "log", "--grep", "--output=x" ), qr/--output=x is not allowed/;
    like refusal( "log", "-e",     "--output=x" ), qr/-e is not allowed/;
};

git_in( "init",   "--quiet",    "--initial-branch", "blead" );
git_in( "config", "user.name",  "t" );
git_in( "config", "user.email", "t\@t" );
$repo->child("a.c")->spew_raw("one\n");
git_in( "add",    "a.c" );
git_in( "commit", "--quiet", "-m", "First commit" );
git_in( "tag",    "v5.44.0" );

subtest "runs an allowed command and returns its output" => sub {
    is [ run_git( "$repo", "log", "--format=%s %D" ) ],
      [ "First commit HEAD -> blead, tag: v5.44.0", 0 ];
    is [ run_git( "$repo", "describe", "--contains", "HEAD" ) ], [ "v5.44.0", 0 ];
};

subtest "returns git's error output and exit code" => sub {
    my ( $text, $failed ) = run_git( "$repo", "show", "nonexistent" );
    like $text, qr/\A\[error output\]\nfatal: .*nonexistent.*\n\[exit code 128\]\z/s;
    is $failed, 1;
};

subtest "returns the refusal as a failure" => sub {
    is [ run_git( "$repo", "log", "--output=x" ) ],
      [ "the option --output=x is not allowed for git log", 1 ];
};

done_testing;
