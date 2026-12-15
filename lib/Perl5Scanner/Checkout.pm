package Perl5Scanner::Checkout;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';

our @EXPORT_OK = qw( update_checkout );

=head1 NAME

Perl5Scanner::Checkout - keep a checkout of perl5's blead for the reviewer to read

=head1 SYNOPSIS

    my $sha = update_checkout($config);

Clones C<checkout_url> at C<checkout_branch> into C<checkout_dir>, or moves an
existing checkout to the branch's newest commit, and returns that commit's sha.
The checkout keeps the full history and all tags, so that the reviewer can check
when something changed and which release first had it. A shallow checkout gets
its history on the next update.

=cut

sub update_checkout ($config) {
    my ( $dir, $url, $branch ) = $config->@{qw( checkout_dir checkout_url checkout_branch )};
    if ( path($dir)->child(".git")->exists ) {
        my @unshallow = path($dir)->child(qw( .git shallow ))->exists ? "--unshallow" : ();
        git( "-C", $dir, "fetch", "--quiet", "--tags", @unshallow, $url, $branch );
        git( "-C", $dir, "reset", "--quiet", "--hard", "FETCH_HEAD" );
        git( "-C", $dir, "clean", "--quiet", "-dffx" );
    }
    else {
        git( "clone", "--quiet", "--branch", $branch, $url, $dir );
    }
    die "can't run git rev-parse: $!\n" unless    #
      open my $rev_parse, "-|", "git", "-C", $dir, "rev-parse", "HEAD";
    chomp( my $sha = <$rev_parse> // "" );
    return $sha;
}

sub git (@args) {
    die "git @args failed with exit code " . ( $? >> 8 ) . "\n" if system "git", @args;
    return;
}

1;
