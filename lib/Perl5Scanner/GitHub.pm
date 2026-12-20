package Perl5Scanner::GitHub;
use strictures 2;
use experimental qw( signatures postderef );

use Cpanel::JSON::XS 'decode_json';
use Feature::Compat::Try;
use Mu;
use Pithub;

=head1 NAME

Perl5Scanner::GitHub - the few GitHub API calls perl5scanner needs

=head1 SYNOPSIS

    my $github = Perl5Scanner::GitHub->new( repo => "Perl/perl5", token => $token );
    my @pulls  = $github->open_pulls;

The token is optional for reading. Tests replace this class with a fake that has
the same methods.

=cut

ro "repo";
lazy token  => sub { undef };
lazy pithub => sub ($self) {
    my ( $user, $repo ) = split m{/}, $self->repo, 2;
    return Pithub->new(
        user            => $user,
        repo            => $repo,
        auto_pagination => 1,
        $self->token ? ( token => $self->token ) : (),
    );
};

sub _check ( $self, $result ) {
    return if $result->success;
    my $response = $result->response;
    my $message  = "";
    try { $message = decode_json( $response->decoded_content )->{message} // "" }
    catch ($error) { }
    die "GitHub API error: "
      . $response->status_line . " for "
      . $response->request->uri
      . ( length $message ? ": $message" : "" ) . "\n";
}

sub _all ( $self, $result ) {
    $self->_check($result);
    my @rows;
    while ( my $row = $result->next ) { push @rows, $row }
    return @rows;
}

sub _one ( $self, $result ) {
    $self->_check($result);
    return $result->content;
}

=head1 METHODS

=head2 open_pulls

Returns the open pull requests as the API's hashrefs.

=cut

sub open_pulls ($self) {
    my $pulls = $self->pithub->pull_requests;
    return $self->_all( $pulls->list( params => { state => "open", per_page => 100 } ) );
}

=head2 open_pull_states

    my %state_of = $github->open_pull_states;

Returns pairs of number and a hashref for every open pull request, with:

=over

=item C<mergeable>

GitHub's mergeable state: C<MERGEABLE>, C<CONFLICTING>, or C<UNKNOWN> while
GitHub works it out.

=item C<review_decision>

GitHub's review decision: C<APPROVED>, C<CHANGES_REQUESTED>, C<REVIEW_REQUIRED>,
or undef.

=item C<approved_by>, C<changes_requested_by>

The logins of the reviewers whose latest review approved or requested changes.

=back

Uses one GraphQL request per 100 pull requests, so it needs a token.

=cut

my $states_query = <<~'END';
    query ( $owner: String!, $name: String!, $after: String ) {
      repository( owner: $owner, name: $name ) {
        pullRequests( states: OPEN, first: 100, after: $after ) {
          pageInfo { hasNextPage endCursor }
          nodes {
            number mergeable reviewDecision
            latestOpinionatedReviews( first: 50 ) { nodes { state author { login } } }
          }
        }
      }
    }
    END

sub open_pull_states ($self) {
    my ( $owner, $name ) = split m{/}, $self->repo, 2;
    my ( %states, $after );
    while (1) {
        my $pulls =
          $self->_graphql( $states_query, owner => $owner, name => $name, after => $after )
          ->{repository}{pullRequests};
        $states{ $_->{number} } = $self->_pull_state($_) for $pulls->{nodes}->@*;
        last if not $pulls->{pageInfo}{hasNextPage};
        $after = $pulls->{pageInfo}{endCursor};
    }
    return %states;
}

# Deleted accounts have no author, and GitHub shows them as "ghost".
sub _pull_state ( $self, $node ) {
    my %logins_by_state;
    push $logins_by_state{ $_->{state} }->@*, $_->{author} ? $_->{author}{login} : "ghost"
      for $node->{latestOpinionatedReviews}{nodes}->@*;
    return {
        mergeable            => $node->{mergeable},
        review_decision      => $node->{reviewDecision},
        approved_by          => $logins_by_state{APPROVED}          // [],
        changes_requested_by => $logins_by_state{CHANGES_REQUESTED} // [],
    };
}

# Dies on errors in the answer, because GraphQL reports them with status 200.
sub _graphql ( $self, $query, %variables ) {
    my $answer = $self->_one(
        $self->pithub->request(
            method => "POST",
            path   => "/graphql",
            data   => { query => $query, variables => \%variables },
        )
    );
    die "GitHub GraphQL error: $answer->{errors}[0]{message}\n" if $answer->{errors};
    return $answer->{data};
}

=head2 pull

    my $pull = $github->pull($number);

=cut

sub pull ( $self, $number )    #
{ $self->_one( $self->pithub->pull_requests->get( pull_request_id => $number ) ) }

=head2 pull_diff

Returns the pull request's diff as bytes, because its files can be in any encoding,
or undef if GitHub refuses to send it because it is too large (more than 20,000
lines or 300 files).

=cut

sub pull_diff ( $self, $number ) {
    my $result = $self->pithub->pull_requests->get(
        pull_request_id => $number,
        headers         => { Accept => "application/vnd.github.diff" },
    );
    # GitHub answers 406 Not Acceptable for diffs over its size limits.
    return undef if $result->response->code == 406;
    $self->_check($result);
    return $result->response->decoded_content( charset => "none" );
}

=head2 pull_commits

Returns the commits of the pull request, oldest first.

=cut

sub pull_commits ( $self, $number ) {
    my $pulls   = $self->pithub->pull_requests;
    my $commits = $pulls->commits( pull_request_id => $number, params => { per_page => 100 } );
    return $self->_all($commits);
}

=head2 comments

Returns the comments on the pull request's conversation.

=cut

sub comments ( $self, $number ) {
    my $comments = $self->pithub->issues->comments;
    return $self->_all( $comments->list( issue_id => $number, params => { per_page => 100 } ) );
}

=head2 review_comments

Returns the comments on lines of the pull request's diff.

=cut

sub review_comments ( $self, $number ) {
    my $comments = $self->pithub->pull_requests->comments;
    return $self->_all(
        $comments->list( pull_request_id => $number, params => { per_page => 100 } ) );
}

=head2 reviews

Returns the pull request's reviews, with their state and summary text.

=cut

sub reviews ( $self, $number ) {
    my $path = sprintf "/repos/%s/pulls/%d/reviews", $self->repo, $number;
    return $self->_all(
        $self->pithub->request( method => "GET", path => $path, params => { per_page => 100 } ) );
}

=head2 token_expires_on

Returns the date the token expires, as C<YYYY-MM-DD>, from the header GitHub
sends with every response to a request with a token. Returns undef without a
token, or for a token that never expires. Asks C</rate_limit>, which doesn't
count against the rate limit.

=cut

sub token_expires_on ($self) {
    return if not $self->token;
    my $result = $self->pithub->request( method => "GET", path => "/rate_limit" );
    $self->_check($result);
    my $expiry = $result->response->header("GitHub-Authentication-Token-Expiration") // "";
    return $expiry =~ /\A(\d{4}-\d\d-\d\d)/ ? $1 : undef;
}

=head2 user_name

Returns the user's display name, or an empty string if they set none.

=cut

sub user_name ( $self, $login )    #
{ $self->_one( $self->pithub->users->get( user => $login ) )->{name} // "" }

=head2 create_comment

    my $comment = $github->create_comment( $number, $body );

Needs a token.

=cut

sub create_comment ( $self, $number, $body ) {
    my $comments = $self->pithub->issues->comments;
    return $self->_one( $comments->create( issue_id => $number, data => { body => $body } ) );
}

1;
