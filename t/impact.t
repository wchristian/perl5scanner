use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny qw( path tempdir );
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Review::Impact qw( pending_impacts assess_impact parse_impact );

my $bin = tempdir;
$bin->child("claude")->spew_raw(<<~'END');
    #!/usr/bin/perl
    use strict;
    use warnings;
    if ( "@ARGV" eq "--version" ) { print "9.9.9 (Claude Code)\n"; exit }
    exit 3 if $ENV{FAKE_CLAUDE_FAIL};
    open my $args, ">", "args.txt" or die;
    print $args join( "\n", @ARGV ), "\n";
    my $seen = join " ", grep -e, qw( pr.md pr.diff );
    my $answer = $ENV{FAKE_CLAUDE_ANSWER} // qq({"impact":6,"reason":"Saw $seen"});
    print qq({"type":"result","is_error":false,"structured_output":$answer,"total_cost_usd":0.1,)
      . qq("modelUsage":{"claude-opus-5-5":{"outputTokens":90}}}\n);
    END
$bin->child("claude")->chmod(0755);
local $ENV{PATH} = "$bin:$ENV{PATH}";

sub state_with_reviews ( $dir, @numbers ) {
    for my $number (@numbers) {
        my $queue = $dir->child( queue => $number, "head$number" );
        write_json(
            $queue->child("pr.json"),
            {
                number             => $number,
                title              => "Pull $number",
                author             => "someone",
                author_association => "NONE",
                url                => "u",
                base_sha           => "base",
                head_sha           => "head$number",
                body               => "Body.",
                commits            => [],
            }
        );
        my $review = $dir->child( reviews => $number, "head$number" );
        $review->mkpath;
        $review->child("pr.md")->spew_utf8("# Pull $number\n");
        $review->child("pr.diff")->spew_utf8("+diff\n");
        write_json( $review->child("review.json"), { summary => "S", findings => [] } );
    }
    my $prompt = $dir->child("impact-prompt.md");
    $prompt->spew_utf8("Rate it, see {{checkout_dir}}.\n");
    my $config_file = $dir->child("config.json");
    write_json(
        $config_file,
        {
            state_dir       => "$dir",
            impact_prompt   => "$prompt",
            claude_settings => "/settings.json",
            checkout_dir    => "/blead",
        }
    );
    return load_config($config_file);
}

subtest "reviewed revisions wait for a rating, newest first" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3, 20, 7 );
    is [ map $_->{number}, pending_impacts($config) ], [ 20, 7, 3 ];
    is scalar pending_impacts($config), 3, "in scalar context, how many";
};

subtest "revisions without a review don't wait for a rating" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3, 7 );
    $dir->child(qw( reviews 7 head7 review.json ))->remove;
    is [ map $_->{number}, pending_impacts($config) ], [3];
};

subtest "an empty state has nothing to rate" => sub {
    my $dir = tempdir;
    is scalar pending_impacts( { state_dir => "$dir" } ), 0;
};

subtest "a rating runs Claude Code in the review's directory" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    my $impact = assess_impact( $config, pending_impacts($config) );
    is [ $impact->@{qw( status impact reason cost_usd model_id attempts )} ],
      [ "rated", 6, "Saw pr.md pr.diff", 0.1, "claude-opus-5-5", 1 ];
    is [ $impact->@{qw( model effort model_id claude_code_version )} ],
      [ "claude-opus-5-5", "medium", "claude-opus-5-5", "9.9.9" ],
      "its record says what it was done with";
    is read_json( $dir->child(qw( reviews 3 head3 impact.json )) )->{impact}, 6;
    my $args = $dir->child(qw( reviews 3 head3 args.txt ))->slurp_utf8;
    like $args, qr/^Rate it, see \/blead\.$/m, "with the impact prompt";
    like $args, qr/^--model\nclaude-opus-5-5\n--effort\nmedium$/m,
      "and the review's model and effort";
    like $args, qr/^--settings\n\/settings\.json$/m, "and the review's settings";
    like $args, qr/^--strict-mcp-config$/m,          "and the review's git tool";
    like $args, qr/^--json-schema\n\{.*"impact"/m,   "and a schema for the answer";
    is [ pending_impacts($config) ], [], "and isn't rated again";
};

subtest "a too large pull request is rated from a pr.md written for it" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    $dir->child( qw( reviews 3 head3 ), $_ )->remove for qw( pr.md pr.diff );
    is assess_impact( $config, pending_impacts($config) )->{reason}, "Saw pr.md";
    like $dir->child(qw( reviews 3 head3 pr.md ))->slurp_utf8, qr/Pull request #3: Pull 3/;
};

subtest "a failed rating is retried until the attempts run out" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    local $ENV{FAKE_CLAUDE_FAIL} = 1;
    is [ assess_impact( $config, pending_impacts($config) )->@{qw( status exit_code )} ],
      [ "failed", 3 ];
    is scalar pending_impacts($config), 1;
    assess_impact( $config, pending_impacts($config) );
    is scalar pending_impacts($config), 0;
};

subtest "an answer in the wrong shape counts as a failed rating" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    local $ENV{FAKE_CLAUDE_ANSWER} = '{"impact":11,"reason":"R"}';
    is [ assess_impact( $config, pending_impacts($config) )->@{qw( status error impact )} ],
      [ "failed", "impact is not a whole number from 0 to 10", undef ];
};

subtest "parse_impact accepts 10" => sub {
    my %answer = ( impact => 10, reason => "R" );
    is [ parse_impact( \%answer ) ], [ \%answer ];
};

subtest "parse_impact accepts 0" => sub {
    my %answer = ( impact => 0, reason => "R" );
    is [ parse_impact( \%answer ) ], [ \%answer ];
};

subtest "parse_impact rejects fractions" => sub {
    my %answer = ( impact => 5.5, reason => "R" );
    is [ parse_impact( \%answer ) ], [ undef, "impact is not a whole number from 0 to 10" ];
};

subtest "parse_impact rejects a missing impact" => sub {
    my %answer = ( reason => "R" );
    is [ parse_impact( \%answer ) ], [ undef, "impact is not a whole number from 0 to 10" ];
};

subtest "parse_impact rejects a reason that isn't a string" => sub {
    my %answer = ( impact => 3, reason => ["R"] );
    is [ parse_impact( \%answer ) ], [ undef, "reason is not a string" ];
};

subtest "parse_impact rejects a missing answer" => sub {
    is [ parse_impact(undef) ], [ undef, "no structured answer" ];
};

done_testing;
