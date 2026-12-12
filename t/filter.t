# Tests Perl5Scanner::Review::Filter, which leaves findings that ask for nothing
# out of reviews, with a fake claude command.

use Test2::V0;
use strictures 2;
use utf8;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Review::Filter qw( pending_filters filter_findings parse_filter filtered_review );

my $bin = tempdir;
$bin->child("claude")->spew_raw(<<~'END');
    #!/usr/bin/perl
    use strict;
    use warnings;
    exit 3 if $ENV{FAKE_CLAUDE_FAIL};
    open my $args, ">", "args.txt" or die;
    print $args join( "\n", @ARGV ), "\n";
    print qq({"type":"result","is_error":false,"structured_output":$ENV{FAKE_CLAUDE_ANSWER},)
      . qq("total_cost_usd":0.1,"modelUsage":{"claude-opus-5-5":{"outputTokens":90}}}\n);
    END
$bin->child("claude")->chmod(0755);
local $ENV{PATH}               = "$bin:$ENV{PATH}";
local $ENV{FAKE_CLAUDE_ANSWER} = '{"decisions":[{"number":1,"keep":true,"reason":"A bug"},'
  . '{"number":2,"keep":false,"reason":"Harmless"}],"verdict":"Fix the bug."}';

my @findings = (
    { category => "code", severity => "med", text => "Wrong “quotes”." },
    { category => "test", severity => "low", text => "No test." },
);
my $review = { summary => "S", verdict => "V", findings => \@findings };

sub add_review ( $dir, $number, $data ) {
    my $revision = $dir->child( reviews => $number, "head$number" );
    $revision->mkpath;
    write_json( $revision->child("review.json"), $data );
    return $revision;
}

sub config_in ($dir) {
    my $prompt = $dir->child("filter-prompt.md");
    $prompt->spew_utf8("Filter this:\n\n{{report}}\n");
    my $config_file = $dir->child("config.json");
    write_json( $config_file,
        { state_dir => "$dir", filter_prompt => "$prompt", claude_settings => "/settings.json" } );
    return load_config($config_file);
}

subtest "reviews with low findings wait for the filter, newest first" => sub {
    my $dir = tempdir;
    add_review( $dir, 3,  $review );
    add_review( $dir, 20, $review );
    add_review( $dir, 7,  { $review->%*, findings => [ $findings[0] ] } );
    add_review( $dir, 8,  { $review->%*, findings => [] } );
    my $config = config_in($dir);
    is [ map $_->{number}, pending_filters($config) ], [ 20, 3 ];
    is scalar pending_filters($config), 2, "in scalar context, how many";
};

subtest "filtering records the dropped findings and leaves the review alone" => sub {
    my $dir      = tempdir;
    my $revision = add_review( $dir, 3, $review );
    my $config   = config_in($dir);
    my $filter   = filter_findings( $config, pending_filters($config) );
    is [ $filter->@{qw( status verdict dropped cost_usd attempts )} ],
      [ "filtered", "Fix the bug.", [ { number => 2, reason => "Harmless" } ], 0.1, 1 ];
    is read_json( $revision->child("filter.json") ), $filter;
    is read_json( $revision->child("review.json") ), $review;
    my $args = $revision->child("args.txt")->slurp_utf8;
    like $args, qr/^Filter this:$/m,                    "with the filter prompt";
    like $args, qr/"number" : 1,\s+"severity" : "med"/, "numbered findings";
    like $args, qr/Wrong “quotes”\./,                   "in UTF-8";
    like $args, qr/^--json-schema\n\{.*"decisions"/m,   "and a schema for the answer";
    is [ pending_filters($config) ], [], "and isn't filtered again";
};

subtest "a failed filter is retried until the attempts run out" => sub {
    my $dir = tempdir;
    add_review( $dir, 3, $review );
    my $config = config_in($dir);
    local $ENV{FAKE_CLAUDE_FAIL} = 1;
    is [ filter_findings( $config, pending_filters($config) )->@{qw( status exit_code )} ],
      [ "failed", 3 ];
    is scalar pending_filters($config), 1;
    filter_findings( $config, pending_filters($config) );
    is scalar pending_filters($config), 0;
};

sub decide ( $number, $keep ) { +{ number => $number, keep => $keep, reason => "R" } }

subtest "only low findings can be dropped" => sub {
    my %answer = ( decisions => [ decide( 1, 0 ), decide( 2, 0 ) ], verdict => "V2" );
    is [ parse_filter( \%answer, @findings ) ],
      [ { dropped => [ { number => 2, reason => "R" } ], verdict => "V2" } ];
};

subtest "decisions about unknown findings are ignored" => sub {
    my %answer = ( decisions => [ decide( 0, 0 ), decide( 3, 0 ) ], verdict => "V2" );
    is [ parse_filter( \%answer, @findings ) ], [ { dropped => [], verdict => "V2" } ];
};

subtest "parse_filter rejects a missing answer" => sub {
    is [ parse_filter( undef, @findings ) ], [ undef, "no structured answer" ];
};

subtest "parse_filter rejects missing decisions" => sub {
    is [ parse_filter( { verdict => "V2" }, @findings ) ], [ undef, "decisions is not a list" ];
};

subtest "parse_filter rejects a missing verdict" => sub {
    is [ parse_filter( { decisions => [] }, @findings ) ], [ undef, "verdict is not a string" ];
};

subtest "a filtered review has the kept findings and the new verdict" => sub {
    my $filter = { dropped => [ { number => 2, reason => "R" } ], verdict => "V2" };
    is filtered_review( $review, $filter ),
      { summary => "S", verdict => "V2", findings => [ $findings[0] ] };
};

subtest "a review with nothing dropped keeps the reviewer's verdict" => sub {
    is filtered_review( $review, { dropped => [], verdict => "V2" } ), $review;
};

subtest "a review that wasn't filtered yet stays as it is" => sub {
    is filtered_review( $review, {} ), $review;
};

done_testing;
