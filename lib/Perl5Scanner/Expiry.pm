package Perl5Scanner::Expiry;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';
use Time::Piece;
use Perl5Scanner::Files qw( read_json today );

our @EXPORT_OK = qw( expiry_items expiry_warnings );

=head1 NAME

Perl5Scanner::Expiry - when the tokens and the HTTPS certificate run out

=head1 SYNOPSIS

    my @items    = expiry_items($config);       # everything with a known date
    my @warnings = expiry_warnings($config);    # only those that need renewing soon

Three things expire and stop the reports from updating:

=over

=item * the GitHub token: F<bin/fetch> records its expiry date, which GitHub
reports, in C<github_token.json> in the state directory;

=item * the Claude Code token: Claude Code doesn't report its expiry date, so
it goes into the configuration as C<claude_token_expires>, C<YYYY-MM-DD>;

=item * the HTTPS certificate: F<deploy/renew-cert> records its expiry date in
C<certificate.json> in the state directory.

=back

Tokens get a warning C<token_warning_days> before they expire. The certificate
renews itself about 30 days before it expires, so it gets a warning only
C<certificate_warning_days> before, which means its renewal has stopped working.

Each item is a hashref with C<name>, C<expires_on>, C<days_left>, C<warn> and,
when C<warn> is true, a C<message>.

=cut

sub expiry_items ( $config, $today = today() ) {
    my $state_dir = path( $config->{state_dir} );
    my @sources   = (
        [
            "GitHub token" => read_json( $state_dir->child("github_token.json"), {} )->{expires_on},
            $config->{token_warning_days},
            "renew it in GitHub's token settings and install it for p5post",
        ],
        [
            "Claude Code token" => $config->{claude_token_expires},
            $config->{token_warning_days},
            "create a new one with claude setup-token, install it and update claude_token_expires",
        ],
        [
            "HTTPS certificate" =>
              read_json( $state_dir->child("certificate.json"), {} )->{expires_on},
            $config->{certificate_warning_days},
            "its daily renewal has stopped working: check deploy/renew-cert",
        ],
    );
    return map item( $today, $_->@* ), grep $_->[1], @sources;
}

sub item ( $today, $name, $expires_on, $warning_days, $advice ) {
    my $days_left = ( date($expires_on) - date($today) )->days;
    my %item      = (
        name       => $name,
        expires_on => $expires_on,
        days_left  => 0 + sprintf( "%.0f", $days_left ),
    );
    $item{warn}    = $item{days_left} <= $warning_days ? 1 : 0;
    $item{message} = message( \%item, $advice ) if $item{warn};
    return \%item;
}

sub date ($ymd) { Time::Piece->strptime( $ymd, "%Y-%m-%d" ) }

sub message ( $item, $advice ) {
    my ( $name, $expires_on, $days_left ) = $item->@{qw( name expires_on days_left )};
    return "The $name expired on $expires_on, so the reports have stopped updating: $advice."
      if $days_left < 0;
    my $when = $days_left == 0 ? "today" : $days_left == 1 ? "tomorrow" : "in $days_left days";
    return "The $name expires $when, on $expires_on: $advice.";
}

sub expiry_warnings ( $config, $today = today() )    #
{ grep $_->{warn}, expiry_items( $config, $today ) }

1;
