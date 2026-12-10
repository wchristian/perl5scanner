package Perl5Scanner;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';
use Perl5Scanner::Files 'load_config';
use Perl5Scanner::GitHub;

our @EXPORT_OK = qw( config_from_env github_client );

=head1 NAME

Perl5Scanner - LLM review reports for perl5 pull requests, linked by a non-LLM bot

=head1 DESCRIPTION

The work is split into four steps, each a script in F<bin/> that runs as its own
user in the chroot, so that the user running the LLM never holds a GitHub token:
F<bin/fetch>, F<bin/review>, F<bin/render> and F<bin/post>. F<deploy/run> runs
them in order from cron. See F<README.md>.

=head1 FUNCTIONS

=head2 config_from_env

Loads the configuration from the file named in C<PERL5SCANNER_CONFIG>, by
default F</etc/perl5scanner.json>.

=cut

sub config_from_env { load_config( $ENV{PERL5SCANNER_CONFIG} || "/etc/perl5scanner.json" ) }

=head2 github_client

    my $github = github_client($config);

A L<Perl5Scanner::GitHub> with the token from C<github_token_file>, if that
file is readable.

=cut

sub github_client ($config) {
    my $token_file = path( $config->{github_token_file} );
    my $token      = -r $token_file ? $token_file->slurp_raw =~ s/\s+//gr : undef;
    return Perl5Scanner::GitHub->new( repo => $config->{repo}, token => $token );
}

1;
