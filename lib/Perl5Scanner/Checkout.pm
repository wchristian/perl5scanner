package Perl5Scanner::Checkout;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';

our @EXPORT_OK = qw( update_checkout );

=head1 NAME

Perl5Scanner::Checkout - keep a shallow checkout of perl5's blead for the reviewer to read

=head1 SYNOPSIS

    my $sha = update_checkout($config);

Clones C<checkout_url> at C<checkout_branch> into C<checkout_dir> with depth 1,
or moves an existing checkout to the branch's newest commit, and returns that
commit's sha. Only the newest commit is kept, so the checkout stays small.

=cut

sub update_checkout ($config) {
    my ( $dir, $url, $branch ) = $config->@{qw( checkout_dir checkout_url checkout_branch )};
    if ( path($dir)->child(".git")->exists ) {
        git( "-C", $dir, "fetch", "--quiet", "--depth", 1, $url, $branch );
        git( "-C", $dir, "reset", "--quiet", "--hard",  "FETCH_HEAD" );
        git( "-C", $dir, "clean", "--quiet", "-dffx" );
    }
    else {
        git( "clone", "--quiet", "--depth", 1, "--branch", $branch, $url, $dir );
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
