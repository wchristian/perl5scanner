use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Files 'write_json';
use Perl5Scanner::Expiry qw( expiry_items expiry_warnings );

sub config_in ( $dir, %fields ) {
    return {
        state_dir                => "$dir",
        token_warning_days       => 30,
        certificate_warning_days => 21,
        %fields,
    };
}

subtest "nothing is known without dates" => sub {
    my $dir = tempdir;
    is [ expiry_items( config_in($dir), "2027-01-01" ) ], [];
};

subtest "a token far from expiry is listed without a warning" => sub {
    my $dir = tempdir;
    is [ expiry_items( config_in( $dir, claude_token_expires => "2027-12-10" ), "2027-01-01" ) ],
      [ { name => "Claude Code token", expires_on => "2027-12-10", days_left => 343, warn => 0 } ];
};

subtest "a token within the warning days gets a warning" => sub {
    my $dir = tempdir;
    my ($warning) =
      expiry_warnings( config_in( $dir, claude_token_expires => "2027-12-10" ), "2027-11-20" );
    is $warning->{days_left}, 20;
    like $warning->{message},
      qr/^The Claude Code token expires in 20 days, on 2027-12-10: create a new one/;
};

subtest "a token expiring tomorrow says so" => sub {
    my $dir = tempdir;
    my ($warning) =
      expiry_warnings( config_in( $dir, claude_token_expires => "2027-12-10" ), "2027-12-09" );
    like $warning->{message}, qr/expires tomorrow, on 2027-12-10/;
};

subtest "an expired token says the reports have stopped" => sub {
    my $dir = tempdir;
    my ($warning) =
      expiry_warnings( config_in( $dir, claude_token_expires => "2027-12-10" ), "2027-12-12" );
    like $warning->{message}, qr/expired on 2027-12-10, so the reports have stopped updating/;
};

subtest "the GitHub token's date comes from the state directory" => sub {
    my $dir = tempdir;
    write_json( $dir->child("github_token.json"), { expires_on => "2027-12-01" } );
    is [ map $_->{name}, expiry_warnings( config_in($dir), "2027-11-15" ) ], ["GitHub token"];
};

subtest "a GitHub token that never expires gets no item" => sub {
    my $dir = tempdir;
    write_json( $dir->child("github_token.json"), { expires_on => undef } );
    is [ expiry_items( config_in($dir), "2027-11-15" ) ], [];
};

subtest "the certificate warns later than the tokens" => sub {
    my $dir = tempdir;
    write_json( $dir->child("certificate.json"), { expires_on => "2027-03-10" } );
    is [ expiry_warnings( config_in($dir), "2027-02-10" ) ], [],
      "28 days left: still renewing by itself";
    like [ expiry_warnings( config_in($dir), "2027-02-20" ) ],
      [ { name => "HTTPS certificate", message => qr/renewal has stopped working/ } ],
      "18 days left";
};

done_testing;
