package Perl5Scanner::Files;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Cpanel::JSON::XS;
use Path::Tiny 'path';
use POSIX 'strftime';
use Time::Piece ();

our @EXPORT_OK = qw( load_config read_json write_json now_iso today iso_time iso_epoch );

=head1 NAME

Perl5Scanner::Files - configuration, JSON files and timestamps shared by the perl5scanner steps

=head1 FUNCTIONS

=head2 load_config

    my $config = load_config("/etc/perl5scanner.json");

Reads the configuration and fills in defaults for every key it leaves out.
See F<deploy/config.example.json> for the keys.

=cut

my %config_defaults = (
    repo                     => "Perl/perl5",
    state_dir                => "/var/lib/perl5scanner",
    out_dir                  => "/out",
    base_url                 => "http://localhost",
    prompt                   => "/opt/perl5scanner/prompt.md",
    merge_prompt             => "/opt/perl5scanner/merge-prompt.md",
    consolidate_prompt       => "/opt/perl5scanner/consolidate-prompt.md",
    impact_prompt            => "/opt/perl5scanner/impact-prompt.md",
    platform_prompt          => "/opt/perl5scanner/platform-prompt.md",
    claude_settings          => "/opt/perl5scanner/deploy/claude-settings.json",
    claude_mcp_config        => "/opt/perl5scanner/deploy/claude-mcp.json",
    model                    => "claude-opus-5-5",
    effort                   => "medium",
    max_new_per_run          => 5,
    max_reviews_per_day      => 20,
    max_diff_bytes           => 400_000,
    max_linked_issues        => 5,
    max_issue_chars          => 20_000,
    review_timeout           => 900,
    review_attempts          => 2,
    post_enabled             => 0,
    bot_login                => "",
    github_token_file        => "/home/p5post/.github-token",
    code_url                 => "https://github.com/wchristian/perl5scanner",
    code_dir                 => "/opt/perl5scanner",
    checkout_dir             => "/var/lib/perl5scanner/perl5",
    checkout_url             => "https://github.com/Perl/perl5.git",
    checkout_branch          => "blead",
    pr_repo_dir              => "/var/lib/perl5scanner/perl5-prs.git",
    claude_token_expires     => "",
    token_warning_days       => 30,
    certificate_warning_days => 21,
    schedule_minutes         => 5,
);

sub load_config ($file) { +{ %config_defaults, read_json($file)->%* } }

=head2 read_json

    my $data = read_json( $file, $default );

Returns the decoded content of the file, or C<$default> if the file doesn't exist.

=cut

my $json = Cpanel::JSON::XS->new->utf8->canonical->pretty;

sub read_json ( $file, $default = undef ) {
    $file = path($file);
    return $default if not $file->exists;
    return $json->decode( $file->slurp_raw );
}

=head2 write_json

    write_json( $file, $data );

Writes the data atomically, creating missing parent directories.

=cut

sub write_json ( $file, $data ) {
    $file = path($file);
    $file->parent->mkpath;
    $file->spew_raw( $json->encode($data) );
    return;
}

=head2 now_iso, today

UTC timestamps, C<2026-12-10T18:00:00Z> and C<2026-12-10>.

=cut

sub now_iso { iso_time(time) }
sub today   { strftime "%Y-%m-%d", gmtime }

=head2 iso_time, iso_epoch

    my $iso   = iso_time($epoch);
    my $epoch = iso_epoch($iso);

Convert between epoch seconds and UTC timestamps like C<2026-12-10T18:00:00Z>.

=cut

sub iso_time  ($epoch) { strftime "%Y-%m-%dT%H:%M:%SZ", gmtime $epoch }
sub iso_epoch ($iso)   { Time::Piece->strptime( $iso, "%Y-%m-%dT%H:%M:%SZ" )->epoch }

1;
