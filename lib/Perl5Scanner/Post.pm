package Perl5Scanner::Post;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';
use Perl5Scanner::Files qw( read_json write_json now_iso );

our @EXPORT_OK = qw( post_links comment_text );

=head1 NAME

Perl5Scanner::Post - post one fixed comment per pull request, linking its report

=head1 SYNOPSIS

    my @actions = post_links( github => $github, config => $config, reports => \@reports );

For every open pull request in C<@reports> (as returned by
L<Perl5Scanner::Render/render_all>) that has no entry in C<posted.json> yet, posts
L</comment_text> on it, unless the bot already commented there, and records it.
No LLM output goes into the comment: it is a fixed text with the report's URL.

Unless C<post_enabled> is set in the configuration, it only records the pull
request as a dry run, so that each one is reported once. Pull requests recorded
as dry runs are never posted on later; remove their entries from C<posted.json>
to post there after all.

Returns a list of strings describing what it did.

=cut

sub comment_text ( $config, $number ) {
    my $url = "$config->{base_url}/pr/$number.html";
    return
        "An automated, LLM-generated review of this pull request is available at $url\n\n"
      . "It may be wrong and is not a requirement: use it or ignore it as you see fit."
      . " No LLM wrote or posted this comment; a plain script did ($config->{code_url}).\n";
}

sub post_links (%args) {
    my ( $github, $config, $reports ) = @args{qw( github config reports )};
    my $posted_file = path( $config->{state_dir} )->child("posted.json");
    my $posted      = read_json( $posted_file, {} );
    my @actions;
    for my $report ( grep +( $_->{state} eq "open" ), $reports->@* ) {
        my $number = $report->{number};
        next if $posted->{$number};
        $posted->{$number} = post_one( $github, $config, $number );
        write_json( $posted_file, $posted );
        push @actions, "#$number: $posted->{$number}{action}";
    }
    return @actions;
}

sub post_one ( $github, $config, $number ) {
    my %entry = ( at => now_iso() );
    return { %entry, action => "dry run, not posted" }  if not $config->{post_enabled};
    die "post_enabled is set, but bot_login is empty\n" if not $config->{bot_login};
    my ($existing) = grep +( lc $_->{user}{login} eq lc $config->{bot_login} ),
      $github->comments($number);
    return { %entry, action => "already commented", url => $existing->{html_url} } if $existing;
    my $comment = $github->create_comment( $number, comment_text( $config, $number ) );
    return { %entry, action => "posted", url => $comment->{html_url} };
}

1;
