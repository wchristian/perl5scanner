# Tests Perl5Scanner::Review::Second, which reviews a revision a second time, with
# a fake claude command.

use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Review::Second qw( pending_second_reviews review_again );

my $bin = tempdir;
$bin->child("claude")->spew_raw(<<~'END');
    #!/usr/bin/perl
    use strict;
    use warnings;
    if ( "@ARGV" eq "--version" ) { print "9.9.9 (Claude Code)\n"; exit }
    exit 3 if $ENV{FAKE_CLAUDE_FAIL};
    my $seen = join " ", sort glob "*";
    my ($prompt) = grep /^Review/, @ARGV;
    print qq({"type":"result","is_error":false,"structured_output":)
      . qq({"summary":"Saw $seen","verdict":"$prompt","findings":[]},)
      . qq("total_cost_usd":0.5,"modelUsage":{"claude-opus-5-6":{"outputTokens":90}}}\n);
    END
$bin->child("claude")->chmod(0755);
local $ENV{PATH} = "$bin:$ENV{PATH}";

sub add_review ( $dir, $number, %meta ) {
    my $revision = $dir->child( reviews => $number, "head$number" );
    $revision->mkpath;
    $revision->child($_)->spew_raw("content of $_") for qw( pr.md pr.diff commits.diff );
    write_json( $revision->child("review.json"),
        { summary => "S", verdict => "V", findings => [] } );
    write_json( $revision->child("meta.json"), { status => "reviewed", %meta } );
    return $revision;
}

sub config_in ($dir) {
    my $prompt = $dir->child("prompt.md");
    $prompt->spew_utf8("Review at {{blead_sha}}.");
    write_json( $dir->child("blead.json"), { sha => "bleadsha" } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file,
        { state_dir => "$dir", prompt => "$prompt", claude_settings => "/settings.json" } );
    return load_config($config_file);
}

subtest "revisions marked for two reviews wait for the second one, newest first" => sub {
    my $dir = tempdir;
    add_review( $dir, 3,  review_twice => 1 );
    add_review( $dir, 20, review_twice => 1 );
    add_review( $dir, 7 );
    my $config = config_in($dir);
    is [ map $_->{number}, pending_second_reviews($config) ], [ 20, 3 ];
    is scalar pending_second_reviews($config), 2, "in scalar context, how many";
};

subtest "the second review uses the review prompt and can't see the first review" => sub {
    my $dir      = tempdir;
    my $revision = add_review( $dir, 3, review_twice => 1 );
    my $config   = config_in($dir);
    my $second   = review_again( $config, pending_second_reviews($config) );
    is [ $second->@{qw( status summary verdict findings cost_usd )} ],
      [ "reviewed", "Saw commits.diff pr.diff pr.md", "Review at bleadsha.", [], 0.5 ];
    is [ $second->@{qw( model effort model_id claude_code_version )} ],
      [ "claude-opus-5-6", "medium", "claude-opus-5-6", "9.9.9" ],
      "its record says what it was done with";
    is read_json( $revision->child("second.json") ),            $second;
    is read_json( $revision->child("review.json") )->{summary}, "S", "the first review stays";
    is [ grep -d, $revision->children ],    [], "the copies of the files are gone";
    is [ pending_second_reviews($config) ], [], "and it isn't reviewed again";
};

subtest "a failed second review is retried until the attempts run out" => sub {
    my $dir = tempdir;
    add_review( $dir, 3, review_twice => 1 );
    my $config = config_in($dir);
    local $ENV{FAKE_CLAUDE_FAIL} = 1;
    is [ review_again( $config, pending_second_reviews($config) )->@{qw( status exit_code )} ],
      [ "failed", 3 ];
    is scalar pending_second_reviews($config), 1;
    review_again( $config, pending_second_reviews($config) );
    is scalar pending_second_reviews($config), 0;
};

subtest "the second review also sees the issues that the pull request fixes or mentions" => sub {
    my $dir = tempdir;
    add_review( $dir, 3, review_twice => 1 )->child("issues.md")->spew_raw("content of issues.md");
    my $config = config_in($dir);
    is review_again( $config, pending_second_reviews($config) )->{summary},
      "Saw commits.diff issues.md pr.diff pr.md";
};

done_testing;
