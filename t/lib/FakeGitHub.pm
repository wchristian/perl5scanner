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
map pull request numbers to lists of API-shaped hashrefs, C<mergeable> maps
them to GitHub's mergeable state, C<MERGEABLE> where it has none,
C<review_states> to the review fields of C<open_pull_states>, and
C<commit_count> to the number of commits, 1 where it has none. C<closing> maps
them to the numbers of the issues GitHub links as closed by them, and
C<issue_threads> maps issue numbers to issues shaped like those of
C<issues>. With C<issues_fail>, both of those calls die.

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
lazy review_states  => sub { {} };
lazy commit_count   => sub { {} };
lazy closing        => sub { {} };
lazy issue_threads  => sub { {} };
rw issues_fail => ( required => 0 );

sub open_pulls ($self) { grep +( $_->{state} eq "open" ), $self->pulls->@* }

sub open_pull_states ($self)    #
{ map +( $_->{number} => $self->pull_state( $_->{number} ) ), $self->open_pulls }

sub pull_state ( $self, $number ) {
    return {
        mergeable            => $self->mergeable->{$number} // "MERGEABLE",
        review_decision      => undef,
        approved_by          => [],
        changes_requested_by => [],
        ( $self->review_states->{$number} // {} )->%*,
    };
}

sub pull ( $self, $number ) {
    my ($open) = grep +( $_->{number} == $number ), $self->pulls->@*;
    my $pull   = $self->closed->{$number} // $open // die "no pull $number\n";
    return { additions => 3, deletions => 1, changed_files => 1, $pull->%* };
}

sub pull_diff ( $self, $number ) {
    return $self->diffs->{$number} if exists $self->diffs->{$number};
    return "diff --git a/x b/x\n+change $number\n";
}

sub pull_commits ( $self, $number ) {
    my $count = $self->commit_count->{$number} // 1;
    return
      map +{ sha => "c$number" . ( $_ > 1 ? "-$_" : "" ), commit => { message => "Fix $number" } },
      1 .. $count;
}

sub comments        ( $self, $number ) { ( $self->comment->{$number}        // [] )->@* }
sub review_comments ( $self, $number ) { ( $self->review_comment->{$number} // [] )->@* }
sub reviews         ( $self, $number ) { ( $self->review->{$number}         // [] )->@* }
sub user_name       ( $self, $login )  { $self->names->{$login} // "" }

sub closing_issues ( $self, $number ) {
    die "GitHub GraphQL error: broken\n" if $self->issues_fail;
    return ( $self->closing->{$number} // [] )->@*;
}

sub issues ( $self, @numbers ) {
    die "GitHub GraphQL error: broken\n" if $self->issues_fail;
    return grep defined, map $self->issue_threads->{$_}, @numbers;
}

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
