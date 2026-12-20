package Perl5Scanner::Review::Filter;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';

our @EXPORT_OK = 'filtered_review';

=head1 NAME

Perl5Scanner::Review::Filter - leave findings that ask for nothing out of an older review

=head1 SYNOPSIS

    my $shown = filtered_review( $review, $filter );

Until 2026-12-20, each revision was reviewed once, and a follow-up decided which
findings with severity C<low> ask for nothing. Its record, C<filter.json>, lists them
as C<dropped>, with C<number>, counted from 1, and C<reason>, and has a new
C<verdict>. L<Perl5Scanner::Review::Merge> does this for newer reviews.

=head2 filtered_review

Returns the review without the dropped findings and with the filter's verdict, or
the review itself if nothing was dropped.

=cut

sub filtered_review ( $review, $filter ) {
    my %dropped = map +( $_->{number} => 1 ), ( $filter->{dropped} // [] )->@*;
    return $review if not %dropped;
    my @findings = $review->{findings}->@*;
    my @kept     = map $findings[ $_ - 1 ], grep !$dropped{$_}, 1 .. @findings;
    return { $review->%*, verdict => $filter->{verdict}, findings => \@kept };
}

1;
