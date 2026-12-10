use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use FakeGitHub;
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Post qw( post_links comment_text );

sub config_in ( $dir, %overrides ) {
    my $file = $dir->child("config.json");
    write_json( $file, { state_dir => "$dir", base_url => "https://reviews.example", %overrides } );
    return load_config($file);
}

my @reports = ( { number => 4, state => "open" }, { number => 3, state => "closed" } );

subtest "dry runs record each pull request once and post nothing" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new;
    my $config = config_in($dir);
    is [ post_links( github => $github, config => $config, reports => \@reports ) ],
      ["#4: dry run, not posted"];
    is [ post_links( github => $github, config => $config, reports => \@reports ) ], [],
      "not repeated";
    is $github->created, [];
};

subtest "posting needs the bot's login" => sub {
    my $dir = tempdir;
    like dies {
        post_links(
            github  => FakeGitHub->new,
            config  => config_in( $dir, post_enabled => 1 ),
            reports => \@reports
        )
    }, qr/bot_login is empty/;
};

subtest "posts the fixed comment on open pull requests" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new;
    my $config = config_in( $dir, post_enabled => 1, bot_login => "p5bot" );
    is [ post_links( github => $github, config => $config, reports => \@reports ) ], ["#4: posted"];
    is $github->created, [ { number => 4, body => comment_text( $config, 4 ) } ];
    like comment_text( $config, 4 ), qr{https://reviews\.example/pr/4\.html};
    is read_json( $dir->child("posted.json") )->{4}{url},
      "https://github.com/Perl/perl5/pull/4#issuecomment-1";
};

subtest "doesn't post again where the bot already commented" => sub {
    my $dir    = tempdir;
    my $github = FakeGitHub->new(
        comment => { 4 => [ { user => { login => "P5Bot" }, html_url => "old" } ] } );
    my $config = config_in( $dir, post_enabled => 1, bot_login => "p5bot" );
    is [ post_links( github => $github, config => $config, reports => \@reports ) ],
      ["#4: already commented"];
    is $github->created, [];
};

done_testing;
