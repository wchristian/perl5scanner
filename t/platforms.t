use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

# Tests Perl5Scanner::Review::Platforms, which tags reviewed pull requests with
# the platforms they are about, with a fake claude command.

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny qw( path tempdir );
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Review::Platforms qw( pending_platforms tag_platforms parse_platforms );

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
    my $answer = $ENV{FAKE_CLAUDE_ANSWER}
      // qq({"platforms":["msvc","windows"],"at_risk":[],"reason":"Saw $seen"});
    print qq({"type":"result","is_error":false,"structured_output":$answer,"total_cost_usd":0.1,)
      . qq("modelUsage":{"claude-opus-5-5":{"outputTokens":90}}}\n);
    END
$bin->child("claude")->chmod(0755);
local $ENV{PATH} = "$bin:$ENV{PATH}";

sub state_with_reviews ( $dir, @numbers ) {
    for my $number (@numbers) {
        write_json(
            $dir->child( queue => $number, "head$number", "pr.json" ),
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
    my $prompt = $dir->child("platform-prompt.md");
    $prompt->spew_utf8("Tag it, see {{checkout_dir}}.\n");
    my $config_file = $dir->child("config.json");
    write_json(
        $config_file,
        {
            state_dir       => "$dir",
            platform_prompt => "$prompt",
            claude_settings => "/settings.json",
            checkout_dir    => "/blead",
        }
    );
    return load_config($config_file);
}

subtest "reviewed revisions wait for tags, newest first" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3, 20, 7 );
    is [ map $_->{number}, pending_platforms($config) ], [ 20, 7, 3 ];
    is scalar pending_platforms($config), 3, "in scalar context, how many";
};

subtest "tagging runs Claude Code in the review's directory" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    my $tags   = tag_platforms( $config, pending_platforms($config) );
    is [ $tags->@{qw( status platforms at_risk reason cost_usd attempts )} ],
      [ "tagged", [qw( windows msvc )], [], "Saw pr.md pr.diff", 0.1, 1 ];
    is [ $tags->@{qw( model effort model_id claude_code_version )} ],
      [ "claude-opus-5-5", "medium", "claude-opus-5-5", "9.9.9" ],
      "its record says what it was done with";
    is read_json( $dir->child(qw( reviews 3 head3 platforms.json )) )->{platforms},
      [qw( windows msvc )];
    my $args = $dir->child(qw( reviews 3 head3 args.txt ))->slurp_utf8;
    like $args, qr/^Tag it, see \/blead\.$/m,              "with the platform prompt";
    like $args, qr/^--settings\n\/settings\.json$/m,       "and the review's settings";
    like $args, qr/^--json-schema\n\{.*"at_risk".*"zos"/m, "and a schema with the tags";
    is [ pending_platforms($config) ], [], "and isn't tagged again";
};

subtest "a too large pull request is tagged from a pr.md written for it" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    $dir->child( qw( reviews 3 head3 ), $_ )->remove for qw( pr.md pr.diff );
    is tag_platforms( $config, pending_platforms($config) )->{reason}, "Saw pr.md";
};

subtest "a failed tagging is retried until the attempts run out" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    local $ENV{FAKE_CLAUDE_FAIL} = 1;
    is [ tag_platforms( $config, pending_platforms($config) )->@{qw( status exit_code )} ],
      [ "failed", 3 ];
    is scalar pending_platforms($config), 1;
    tag_platforms( $config, pending_platforms($config) );
    is scalar pending_platforms($config), 0;
};

subtest "an answer in the wrong shape counts as a failed tagging" => sub {
    my $dir    = tempdir;
    my $config = state_with_reviews( $dir, 3 );
    local $ENV{FAKE_CLAUDE_ANSWER} = '{"platforms":["plan9"],"at_risk":[],"reason":"R"}';
    is [ tag_platforms( $config, pending_platforms($config) )->@{qw( status error platforms )} ],
      [ "failed", "platforms is not a non-empty list of known tags", undef ];
};

subtest "parse_platforms keeps a valid answer" => sub {
    is [ parse_platforms( { platforms => ["vms"], at_risk => ["windows"], reason => "R" } ) ],
      [ { platforms => ["vms"], at_risk => ["windows"], reason => "R" } ];
};

subtest "parse_platforms puts tags in the order of the list and drops duplicates" => sub {
    is parse_platforms( { platforms => [qw( msvc windows msvc )], at_risk => [], reason => "R" } )
      ->{platforms}, [qw( windows msvc )];
};

subtest "parse_platforms drops all next to specific platforms" => sub {
    is parse_platforms( { platforms => [qw( all clang )], at_risk => [], reason => "R" } )
      ->{platforms}, ["clang"];
};

subtest "parse_platforms drops at-risk platforms that are targeted" => sub {
    is parse_platforms(
        { platforms => ["windows"], at_risk => [qw( windows vms )], reason => "R" } )->{at_risk},
      ["vms"];
};

subtest "parse_platforms drops all from the at-risk platforms" => sub {
    is parse_platforms( { platforms => ["all"], at_risk => ["all"], reason => "R" } )->{at_risk},
      [];
};

subtest "parse_platforms rejects an empty list of platforms" => sub {
    is [ parse_platforms( { platforms => [], at_risk => [], reason => "R" } ) ],
      [ undef, "platforms is not a non-empty list of known tags" ];
};

subtest "parse_platforms rejects unknown at-risk platforms" => sub {
    is [ parse_platforms( { platforms => ["all"], at_risk => ["plan9"], reason => "R" } ) ],
      [ undef, "at_risk is not a list of known tags" ];
};

subtest "parse_platforms rejects missing at-risk platforms" => sub {
    is [ parse_platforms( { platforms => ["all"], reason => "R" } ) ],
      [ undef, "at_risk is not a list of known tags" ];
};

subtest "parse_platforms rejects a reason that isn't a string" => sub {
    is [ parse_platforms( { platforms => ["all"], at_risk => [], reason => ["R"] } ) ],
      [ undef, "reason is not a string" ];
};

subtest "parse_platforms rejects a missing answer" => sub {
    is [ parse_platforms(undef) ], [ undef, "no structured answer" ];
};

done_testing;
