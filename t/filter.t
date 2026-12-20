# Tests Perl5Scanner::Review::Filter, which leaves findings that ask for nothing
# out of older reviews.

use Test2::V0;
use strictures 2;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Perl5Scanner::Review::Filter 'filtered_review';

my @findings = (
    { category => "code", severity => "med", text => "A bug." },
    { category => "test", severity => "low", text => "No test." },
);
my $review = { summary => "S", verdict => "V", findings => \@findings };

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
