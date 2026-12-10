package FakeGitHub;
use strictures 2;
use experimental qw( signatures postderef );

use Mu;

=head1 NAME

FakeGitHub - stands in for Perl5Scanner::GitHub in tests

=head1 SYNOPSIS

    my $github = FakeGitHub->new( pulls => [ fake_pull( number => 12 ) ] );

Keeps pull requests and comments in memory and records created comments in
C<created>.

=cut

lazy pulls   => sub { [] };
lazy closed  => sub { {} };
lazy diffs   => sub { {} };
lazy comment => sub { {} };
lazy created => sub { [] };

sub open_pulls ($self)            { grep +( $_->{state} eq "open" ), $self->pulls->@* }
sub pull       ( $self, $number ) { $self->closed->{$number} // die "no pull $number\n" }

sub pull_diff ( $self, $number )    #
{ $self->diffs->{$number} // "diff --git a/x b/x\n+change $number\n" }

sub pull_commits ( $self, $number )    #
{ +{ sha => "c$number", commit => { message => "Fix $number" } } }

sub comments ( $self, $number ) { ( $self->comment->{$number} // [] )->@* }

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
