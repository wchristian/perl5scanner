package FakeGitHub;
use strictures 2;
use experimental qw( signatures postderef );

use Mu;

=head1 NAME

FakeGitHub - stands in for Perl5Scanner::GitHub in tests

=head1 SYNOPSIS

    my $github = FakeGitHub->new( pulls => [ fake_pull( number => 12 ) ] );

Keeps pull requests, their discussion and user names in memory and records
created comments in C<created>. C<comment>, C<review_comment> and C<review>
map pull request numbers to lists of API-shaped hashrefs, and C<mergeable> maps
them to GitHub's mergeable state, C<MERGEABLE> where it has none.

=cut

lazy pulls          => sub { [] };
lazy closed         => sub { {} };
lazy diffs          => sub { {} };
lazy comment        => sub { {} };
lazy review_comment => sub { {} };
lazy review         => sub { {} };
lazy names          => sub { {} };
lazy created        => sub { [] };
lazy mergeable      => sub { {} };

sub open_pulls ($self) { grep +( $_->{state} eq "open" ), $self->pulls->@* }

sub mergeable_states ($self)    #
{ map +( $_->{number} => $self->mergeable->{ $_->{number} } // "MERGEABLE" ), $self->open_pulls }

sub pull ( $self, $number ) {
    my ($open) = grep +( $_->{number} == $number ), $self->pulls->@*;
    my $pull   = $self->closed->{$number} // $open // die "no pull $number\n";
    return { additions => 3, deletions => 1, changed_files => 1, $pull->%* };
}

sub pull_diff ( $self, $number ) {
    return $self->diffs->{$number} if exists $self->diffs->{$number};
    return "diff --git a/x b/x\n+change $number\n";
}

sub pull_commits ( $self, $number )    #
{ +{ sha => "c$number", commit => { message => "Fix $number" } } }

sub comments        ( $self, $number ) { ( $self->comment->{$number}        // [] )->@* }
sub review_comments ( $self, $number ) { ( $self->review_comment->{$number} // [] )->@* }
sub reviews         ( $self, $number ) { ( $self->review->{$number}         // [] )->@* }
sub user_name       ( $self, $login )  { $self->names->{$login} // "" }

sub create_comment ( $self, $number, $body ) {
    push $self->created->@*, { number => $number, body => $body };
    return { html_url => "https://github.com/Perl/perl5/pull/$number#issuecomment-1" };
}

=head2 fake_pull

    my $pull = FakeGitHub::fake_pull( number => 12, draft => 1 );

A pull request hashref shaped like the API's, with the given fields replaced.

=cut

sub fake_pull (%fields) {
    my $number = $fields{number};
    return {
        number             => $number,
        title              => "Pull $number",
        user               => { login => "author$number" },
        author_association => "CONTRIBUTOR",
        html_url           => "https://github.com/Perl/perl5/pull/$number",
        state              => "open",
        draft              => 0,
        body               => "Body of $number",
        base               => { sha => "base$number" },
        head               => { sha => "head$number" },
        created_at         => "2026-12-01T00:00:00Z",
        updated_at         => "2026-12-02T00:00:00Z",
        %fields,
    };
}

1;
