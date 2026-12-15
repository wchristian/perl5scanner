requires 'strictures', '2';
requires 'experimental';
requires 'Mu';
requires 'Pithub';
requires 'CommonMark';
requires 'Cpanel::JSON::XS';
requires 'Path::Tiny';
requires 'Feature::Compat::Try';
requires 'HTML::Entities';
requires 'Digest::SHA';
requires 'IPC::Run';
requires 'MCP';

on test => sub {
    requires 'Test2::V0';
};
