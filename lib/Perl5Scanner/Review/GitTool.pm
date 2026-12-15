package Perl5Scanner::Review::GitTool;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Encode qw( decode );
use Feature::Compat::Try;
use IPC::Run qw( start timeout );

our @EXPORT_OK = qw( git_command run_git );

=head1 NAME

Perl5Scanner::Review::GitTool - let the reviewer run read-only git commands on the blead checkout

=head1 SYNOPSIS

    my ( $command, $error ) = git_command( $checkout_dir, "log", "--oneline", "-5" );
    my ( $text, $failed )   = run_git( $checkout_dir, "tag", "--contains", "cc8c9ac44e" );

The reviewer reads text written by strangers, so it must not get a shell, and
git itself can write and read files outside the repository (C<--output>,
C<--no-index>, C<--contents>) or start programs (pagers, external diff tools).
So only the subcommands and options listed here pass, matched exactly, and
abbreviated options are refused with them. Every other argument must not start
with C<->, unless it comes after C<--> or is the pattern after C<grep>'s C<-e>.
git runs without a shell, with a clean environment, without system or global
configuration, without pager, gpg or network, for at most 60 seconds, and its
output is cut off after 60,000 bytes.

=head2 git_command

Returns the full command for the arguments, or undef and the reason they were refused.

=head2 run_git

Runs the command and returns its output as text, with git's error output, exit
code and any cut-off noted, and whether it failed.

=cut

my $TIMEOUT_SECONDS = 60;
my $MAX_OUTPUT      = 60_000;

my @history_options = qw(
  --oneline --format= --pretty --pretty= --abbrev-commit --no-abbrev-commit --abbrev --abbrev=
  --decorate --decorate= --no-decorate --graph --source --parents --children
  -p -u --patch --no-patch -s --stat --stat= --shortstat --numstat --summary --raw
  --name-only --name-status -U* --unified= -W --function-context -w --ignore-all-space
  -b --ignore-space-change --ignore-blank-lines --word-diff --word-diff= --minimal
  --patience --histogram --diff-algorithm= --diff-filter= -M* --find-renames
  --find-renames= --no-renames --follow --relative --relative= --full-diff
  -m -c --cc --diff-merges= --no-diff-merges --first-parent --merges --no-merges
  --max-parents= --min-parents= --no-max-parents --no-min-parents
  --reverse --topo-order --date-order --author-date-order --ancestry-path
  --full-history --simplify-by-decoration --left-right --cherry-pick --cherry-mark
  --boundary --all --tags --tags= --branches --branches=
  --date= --since= --until= --after= --before= --author= --author
  --committer= --committer --grep= --grep -i --regexp-ignore-case -E
  --extended-regexp -F --fixed-strings -P --perl-regexp --all-match --invert-grep
  -S* -G* --pickaxe-all --pickaxe-regex -L* -n --max-count= --skip= --count
);
my %subcommands = (
    log        => [@history_options],
    show       => [@history_options],
    "rev-list" => [@history_options],
    blame      => [
        qw(
          -L* -w -M* -C* -s -e -l -t -n -f -p -b --porcelain --line-porcelain --root
          --reverse --first-parent --date= --abbrev= --show-name --show-number
          --show-email --minimal --since= --incremental
        )
    ],
    describe => [
        qw(
          --contains --tags --all --always --long --abbrev= --match= --exclude=
          --first-parent --exact-match --candidates=
        )
    ],
    tag => [
        qw(
          --contains --contains= --no-contains --no-contains= --merged --merged=
          --no-merged --no-merged= --points-at --points-at= --sort= --format=
          -n* -l --list -i --ignore-case
        )
    ],
    "name-rev"   => [qw( --tags --name-only --refs= --exclude= --no-undefined --always )],
    "merge-base" => [qw( --is-ancestor --all --octopus --independent )],
    "rev-parse"  => [qw( --short --short= --verify -q --quiet --abbrev-ref --symbolic-full-name )],
    "ls-tree"    => [
        qw(
          -r -t -d -l --long --name-only --name-status --object-only --full-name
          --full-tree --abbrev --abbrev= --format=
        )
    ],
    grep => [
        qw(
          -n --line-number -i --ignore-case -w --word-regexp -v --invert-match -l
          --files-with-matches -L --files-without-match -c --count -h -H --full-name
          -E --extended-regexp -F --fixed-strings -P --perl-regexp -G --basic-regexp
          -e --and --or --not -A* -B* -C* --context= -p --show-function -W
          --function-context --max-depth= --all-match -o --only-matching --column -I
          --heading --break -q --quiet -m* --max-count=
        )
    ],
);
my %option_patterns = map +( $_ => option_pattern( $subcommands{$_}->@* ) ), keys %subcommands;

# Options with these names are followed by a value that may start with "-".
my %takes_next = ( grep => { "-e" => 1 } );

# tag creates a tag when it gets a name without --list.
my %fixed_options = ( tag => ["--list"] );

my @git_config = qw(
  core.pager=cat color.ui=false core.quotePath=false core.fsmonitor=false protocol.allow=never
  gpg.program=false gpg.ssh.program=false gpg.x509.program=false
);
my %git_env = (
    PATH                => "/usr/bin:/bin",
    LC_ALL              => "C.UTF-8",
    HOME                => "/nonexistent",
    GIT_CONFIG_NOSYSTEM => 1,
    GIT_CONFIG_GLOBAL   => "/dev/null",
    GIT_NO_LAZY_FETCH   => 1,
    GIT_OPTIONAL_LOCKS  => 0,
    GIT_TERMINAL_PROMPT => 0,
);

sub git_command ( $checkout_dir, $subcommand = "", @args ) {
    my $patterns = $option_patterns{$subcommand};
    return ( undef, "git $subcommand is not allowed" ) if not $patterns;
    my ( $after_dashes, $value_next );
    for my $arg (@args) {
        if ( $after_dashes or $value_next ) { $value_next   = 0; next }
        if ( $arg eq "--" )                 { $after_dashes = 1; next }
        next if $arg !~ /\A-/ or $arg =~ /\A-\d+\z/ and $subcommand =~ /\A(?:log|show|rev-list)\z/;
        return ( undef, "the option $arg is not allowed for git $subcommand" ) if $arg !~ $patterns;
        $value_next = $takes_next{$subcommand}{$arg};
    }
    return [
        "git", "--no-pager", ( map +( "-c", $_ ), "safe.directory=$checkout_dir", @git_config ),
        "-C", $checkout_dir, $subcommand, ( $fixed_options{$subcommand} // [] )->@*, @args,
    ];
}

sub option_pattern (@options) {
    my $alternatives = join "|", map option_regex($_), @options;
    return qr/\A(?:$alternatives)\z/;
}

sub option_regex ($option) {
    return quotemeta( $option =~ s/\*\z//r ) . ".*" if $option =~ /\*\z/;
    return quotemeta($option) . ".*"                if $option =~ /=\z/;
    return quotemeta $option;
}

sub run_git ( $checkout_dir, @args ) {
    my ( $command, $error ) = git_command( $checkout_dir, @args );
    return ( $error, 1 ) if not $command;
    my ( $output, $errors, $note ) = ( "", "", "" );
    local %ENV = %git_env;
    my $harness = start $command, \undef, \$output, \$errors, timeout($TIMEOUT_SECONDS);
    try {
        $harness->pump while $harness->pumpable and length $output < $MAX_OUTPUT;
        if ( $harness->pumpable ) {
            $note = "[output cut off after $MAX_OUTPUT bytes]";
            $harness->kill_kill;
        }
        else { $harness->finish }
    }
    catch ($e) {
        die $e if $e !~ /timeout/;
        $harness->kill_kill;
        $note = "[stopped after $TIMEOUT_SECONDS seconds]";
    }
    my $exit = $note ? 0 : $harness->result;
    chomp( $output = decode( "UTF-8", substr $output, 0, $MAX_OUTPUT ) );
    chomp( $errors = decode( "UTF-8", $errors ) );
    my $text = join "\n", grep length, $output, $note,
      ( length $errors ? "[error output]\n$errors" : () ), ( $exit ? "[exit code $exit]" : () );
    return ( $text, $exit ? 1 : 0 );
}

1;
