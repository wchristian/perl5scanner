package Perl5Scanner::Fetch;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';
use Perl5Scanner::Files qw( read_json write_json now_iso );

our @EXPORT_OK = qw( fetch_pulls );

=head1 NAME

Perl5Scanner::Fetch - queue new pull request revisions for review

=head1 SYNOPSIS

    my @queued = fetch_pulls( github => $github, config => $config );

For every open, non-draft pull request whose head commit has no queue entry yet,
writes C<queue/E<lt>numberE<gt>/E<lt>shaE<gt>/pr.json> and C<pr.diff> under the
state directory, newest pull request first, at most C<max_new_per_run> of them.
Diffs larger than C<max_diff_bytes> are not saved, and C<pr.json> marks them as
too large.

Also keeps C<prs.json> up to date: title, author and state of every pull request
that is open or has been queued before, so that the index can show which ones
were merged or closed since.

Returns the queued entries' C<pr.json> data.

=cut

sub fetch_pulls (%args) {
    my ( $github, $config ) = @args{qw( github config )};
    my $state_dir = path( $config->{state_dir} );
    my $prs_file  = $state_dir->child("prs.json");
    my $prs       = read_json( $prs_file, {} );

    my @open = sort { $b->{number} <=> $a->{number} } $github->open_pulls;
    $prs->{ $_->{number} } = pull_summary($_) for @open;
    refresh_closed( $github, $prs, { map +( $_->{number} => 1 ), @open } );

    my @queued;
    for my $pull ( grep !$_->{draft}, @open ) {
        last if @queued >= $config->{max_new_per_run};
        my $dir = $state_dir->child( queue => $pull->{number}, $pull->{head}{sha} );
        next if $dir->child("pr.json")->exists;
        push @queued, queue_pull( $github, $config, $pull, $dir );
    }

    write_json( $prs_file, $prs );
    return @queued;
}

sub pull_summary ($pull) {
    return {
        number             => $pull->{number},
        title              => $pull->{title},
        author             => $pull->{user}{login},
        author_association => $pull->{author_association},
        url                => $pull->{html_url},
        state              => $pull->{merged_at} ? "merged" : $pull->{state},
        updated_at         => $pull->{updated_at},
    };
}

sub refresh_closed ( $github, $prs, $is_open ) {
    for my $number ( grep +( !$is_open->{$_} and $prs->{$_}{state} eq "open" ), keys $prs->%* ) {
        $prs->{$number} = pull_summary( $github->pull($number) );
    }
    return;
}

sub queue_pull ( $github, $config, $pull, $dir ) {
    my $diff      = $github->pull_diff( $pull->{number} );
    my $too_large = length $diff > $config->{max_diff_bytes};
    my %entry     = (
        pull_summary($pull)->%*,
        body       => $pull->{body} // "",
        base_sha   => $pull->{base}{sha},
        head_sha   => $pull->{head}{sha},
        created_at => $pull->{created_at},
        fetched_at => now_iso(),
        diff_bytes => length $diff,
        too_large  => $too_large ? 1 : 0,
        commits    => [ map commit_summary($_), $github->pull_commits( $pull->{number} ) ],
    );
    $dir->mkpath;
    $dir->child("pr.diff")->spew_utf8($diff) if not $too_large;
    write_json( $dir->child("pr.json"), \%entry );
    return \%entry;
}

sub commit_summary ($commit) { +{ sha => $commit->{sha}, message => $commit->{commit}{message} } }

1;
