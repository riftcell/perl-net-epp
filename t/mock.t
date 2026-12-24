#!perl
# Integration tests against a mock EPP registry: epp-test's riftcell/epp-mock
# Docker image (https://github.com/riftcell/epp-test). Without the EPP_MOCK_*
# variables that t/mock/mock.sh prints, every test is skipped:
#
#   eval "$(t/mock/mock.sh up)"
#   prove -l t
#   t/mock/mock.sh down
#
use HTTP::Tiny;
use Test::More;
use Net::EPP::Simple;
use strict;
use warnings;

my %mock = map { $_ => $ENV{"EPP_MOCK_\U$_"} } qw(host port admin_url admin_token ca_file);

plan(skip_all => 'set EPP_MOCK_HOST, EPP_MOCK_ADMIN_URL and EPP_MOCK_CA_FILE: eval "$(t/mock/mock.sh up)"')
  unless ($mock{host} && $mock{admin_url} && $mock{ca_file});

my $http = HTTP::Tiny->new(timeout => 10);

sub admin {
    my ($method, $path, $body) = @_;
    my $response = $http->request(
        $method,
        $mock{admin_url} . $path,
        {
            headers => {
                'authorization' => "Bearer $mock{admin_token}",
                'content-type'  => 'application/yaml',
            },
            (defined($body) ? (content => $body) : ()),
        }
    );
    die("$method $path: $response->{status} $response->{content}") unless ($response->{success});
}

# empties the registry and clears any fault profile.
sub reset_mock {
    admin('DELETE', '/faults');
    admin('POST',   '/reset');
}

# the profile applies to connections opened afterwards.
sub set_faults { admin('PUT', '/faults', shift) }

# a session that verifies the server's certificate against the mock's own CA.
sub session {
    my %params = @_;
    return Net::EPP::Simple->new(
        host    => $mock{host},
        port    => $mock{port} || 7700,
        user    => 'registrar-a',
        pass    => 'secret',
        verify  => 1,
        ca_file => $mock{ca_file},
        timeout => 5,
        %params,
    );
}

sub create_contact {
    my ($epp, $id) = @_;
    return $epp->create_contact({
        id         => $id,
        postalInfo => {
            int => {
                name => 'Test Holder',
                org  => 'Example Inc.',
                addr => {street => ['1 Test Street'], city => 'Testville', sp => 'ON', pc => 'M5V 3T1', cc => 'CA'},
            },
        },
        voice    => '+1.6135550100',
        email    => 'holder@example.com',
        authInfo => 'Contact-Auth-1',
    });
}

subtest 'session' => sub {
    reset_mock();

    my $epp = session();
    ok($epp, 'connects, verifies the certificate and logs in') || diag($Net::EPP::Simple::Error);
    ok($epp->authenticated, '... and is authenticated');
    ok($epp->server_has_object('urn:ietf:params:xml:ns:domain-1.0'), 'the greeting offers domains');

    ok($epp->ping, 'hello answers');
    ok($epp->logout, 'logout');
    is($Net::EPP::Simple::Code, 1500, '... ends the session with 1500');

    my $wrong = session(pass => 'wrong');
    ok(!$wrong, 'a wrong password is refused');
    is($Net::EPP::Simple::Code, 2200, '... with 2200');

    my $untrusted = session(ca_file => '/dev/null');
    ok(!$untrusted, 'a server that does not chain to the CA is refused');
    like($Net::EPP::Simple::Error, qr/Error connecting/, '... while connecting');
};

subtest 'domain lifecycle' => sub {
    reset_mock();
    my $epp = session() || return fail($Net::EPP::Simple::Error);
    ok(create_contact($epp, 'holder-1'), 'create a contact') || diag($Net::EPP::Simple::Error);

    is($epp->check_domain('lifecycle.example'), 1, 'the domain is available');

    ok(
        $epp->create_domain({
            name       => 'lifecycle.example',
            period     => 1,
            registrant => 'holder-1',
            contacts   => {admin => 'holder-1', tech => 'holder-1'},
            authInfo   => 'Domain-Auth-1',
        }),
        'create it'
    ) || diag($Net::EPP::Simple::Error);

    is($epp->check_domain('lifecycle.example'), 0, 'it is no longer available');

    my $info = $epp->domain_info('lifecycle.example');
    is(ref($info),             'HASH',              'info') || return diag($Net::EPP::Simple::Error);
    is($info->{name},          'lifecycle.example', '... has the name');
    is($info->{registrant},    'holder-1',          '... the registrant');
    is($info->{contacts}{tech}, 'holder-1',          '... the contacts');
    like($info->{exDate}, qr/^2027-01-01/, '... and the expiry date on the mock clock');

    ok($epp->renew_domain({name => 'lifecycle.example', cur_exp_date => substr($info->{exDate}, 0, 10), period => 1}), 'renew it')
      || diag($Net::EPP::Simple::Error);
    like($epp->domain_info('lifecycle.example')->{exDate}, qr/^2028-01-01/, '... by a year');

    ok(!$epp->create_domain({name => 'lifecycle.example', registrant => 'holder-1', authInfo => 'x-Auth-2'}), 'creating it again fails');
    is($Net::EPP::Simple::Code, 2302, '... with 2302');

    ok($epp->delete_domain('lifecycle.example'), 'delete it') || diag($Net::EPP::Simple::Error);
    is($epp->check_domain('lifecycle.example'), 1, 'it is available again');

    ok(!$epp->domain_info('missing.example'), 'info on an unknown domain fails');
    is($Net::EPP::Simple::Code, 2303, '... with 2303');
};

subtest 'contacts and hosts' => sub {
    reset_mock();
    my $epp = session() || return fail($Net::EPP::Simple::Error);
    ok(create_contact($epp, 'person-1'), 'create a contact') || diag($Net::EPP::Simple::Error);

    my $contact = $epp->contact_info('person-1');
    is($contact->{id},                         'person-1',  'contact info has the id');
    is($contact->{postalInfo}{int}{addr}{city}, 'Testville', '... and the address');
    is($epp->check_contact('person-1'), 0, 'the id is taken');
    ok($epp->delete_contact('person-1'), 'delete it') || diag($Net::EPP::Simple::Error);

    ok(create_contact($epp, 'holder-1'), 'create a contact for the domain');
    ok($epp->create_domain({name => 'hosts.example', registrant => 'holder-1', authInfo => 'Hosts-Auth-1'}), 'create a domain');
    ok(
        $epp->create_host({
            name  => 'ns1.hosts.example',
            addrs => [{ip => '192.0.2.53', version => 'v4'}, {ip => '2001:db8::53', version => 'v6'}],
        }),
        'create a subordinate host with glue'
    ) || diag($Net::EPP::Simple::Error);

    my $host = $epp->host_info('ns1.hosts.example');
    is($host->{name}, 'ns1.hosts.example', 'host info has the name');
    # info returns each address as {version, addr}; create_host takes {version, ip}.
    is_deeply([sort map { "$_->{version} $_->{addr}" } @{$host->{addrs}}], ['v4 192.0.2.53', 'v6 2001:db8::53'], '... and both addresses');

    ok(!$epp->create_host({name => 'ns1.missing.example', addrs => [{ip => '192.0.2.1', version => 'v4'}]}), 'a host under a missing domain is refused');
    is($Net::EPP::Simple::Code, 2303, '... with 2303');

    ok(!$epp->create_host({name => 'ns1.elsewhere.test', addrs => [{ip => '192.0.2.1', version => 'v4'}]}), 'glue on an external host is refused');
    is($Net::EPP::Simple::Code, 2306, '... with 2306');
};

subtest 'transfer' => sub {
    reset_mock();
    my $sponsor = session() || return fail($Net::EPP::Simple::Error);
    create_contact($sponsor, 'holder-1');
    ok($sponsor->create_domain({name => 'moving.example', registrant => 'holder-1', authInfo => 'Move-Auth-1'}), 'the sponsor creates a domain');

    my $gaining = session(user => 'registrar-b') || return fail($Net::EPP::Simple::Error);
    ok($gaining->domain_transfer_request('moving.example', 'Move-Auth-1', 1), 'another registrar requests a transfer')
      || diag($Net::EPP::Simple::Error);
    is($Net::EPP::Simple::Code, 1001, '... which is pending');

    ok($sponsor->domain_transfer_approve('moving.example'), 'the sponsor approves it') || diag($Net::EPP::Simple::Error);
    is($gaining->domain_info('moving.example')->{clID}, 'registrar-b', 'the domain has moved');

    ok($sponsor->create_domain({name => 'no-period.example', registrant => 'holder-1', authInfo => 'Move-Auth-2'}), 'another domain');

    TODO: {
        local $TODO = 'without a period, the request sends <domain:period unit="y">0</domain:period>';
        local $SIG{__WARN__} = sub {};    # "Use of uninitialized value $period in int"
        ok($gaining->domain_transfer_request('no-period.example', 'Move-Auth-2'), 'the period is optional (RFC 5731)');
    }
};

subtest 'wire faults' => sub {
    reset_mock();
    set_faults(qq{split_writes: "3,1ms"\n});
    my $epp = session();
    ok($epp, 'a greeting and login written 3 bytes at a time are reassembled') || diag($Net::EPP::Simple::Error);
    is($epp && $epp->check_domain('pieces.example'), 1, '... and so is a check');

    #
    # malformed_frame corrupts the first response after login.
    #
    my %expected = (
        zero_length     => qr/bad frame length/,
        length_huge     => qr/exceeds/,
        short_header    => qr/bad frame length|connection closed/i,
        truncate_close  => qr/Connection closed after \d+ of \d+ bytes/,
        length_overflow => qr/Connection closed after \d+ of \d+ bytes/,
    );

    foreach my $kind (sort(keys(%expected))) {
        reset_mock();
        set_faults("malformed_frame: $kind\n");
        my $session = session(reconnect => 0) || return fail($Net::EPP::Simple::Error);

        ok(!defined($session->check_domain('broken.example')), "$kind: the check fails");
        like($Net::EPP::Simple::Error, $expected{$kind}, "$kind: the error says why");
    }

    reset_mock();
};

done_testing;
