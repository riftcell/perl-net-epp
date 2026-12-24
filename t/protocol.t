#!perl
# Tests for the RFC 5734 framing in Net::EPP::Protocol. Everything runs over
# local socket pairs: no network access is needed.
use IO::Handle;
use Socket;
use Test::More;
use Net::EPP::Protocol;
use strict;
use warnings;

plan(skip_all => 'needs fork() and Unix socket pairs') if ($^O eq 'MSWin32');

my $XML = '<?xml version="1.0" encoding="UTF-8"?><epp xmlns="urn:ietf:params:xml:ns:epp-1.0"><hello/></epp>';

#
# returns the reading end of a socket pair; the other end gets $bytes written
# to it in the given pieces (with a short pause between them) and is then
# closed.
#
sub peer_sending {
    my @pieces = @_;

    socketpair(my $reader, my $writer, AF_UNIX, SOCK_STREAM, PF_UNSPEC) || die("socketpair: $!");
    $writer->autoflush(1);

    my $pid = fork();
    die("fork: $!") if (!defined($pid));

    if (0 == $pid) {
        close($reader);
        foreach my $piece (@pieces) {
            print $writer $piece;
            select(undef, undef, undef, 0.02);
        }
        close($writer);
        exit(0);
    }

    close($writer);
    return ($reader, $pid);
}

#
# reads one frame from a peer that sends @pieces; returns the frame, or undef
# and the error.
#
sub read_frame {
    my ($reader, $pid) = peer_sending(@_);

    my $frame = eval { Net::EPP::Protocol->get_frame($reader) };
    my $error = $@;

    close($reader);
    waitpid($pid, 0);

    return ($frame, $error);
}

sub header { pack('N', shift) }

subtest 'prep_frame' => sub {
    my $frame = Net::EPP::Protocol->prep_frame($XML);
    is(length($frame), 4 + length($XML), 'four header bytes, then the XML');
    is(unpack('N', $frame), 4 + length($XML), 'the length counts the header itself');
    is(substr($frame, 4), $XML, 'the XML is sent unchanged');

    #
    # the header must count bytes on the wire, not characters, whether the
    # caller passes a character string or one that is already encoded.
    #
    my $chars = "<x>caf\x{e9} \x{20ac}</x>";
    my $bytes = $chars;
    utf8::encode($bytes);

    foreach my $case (['a character string' => $chars], ['a UTF-8 encoded byte string' => $bytes]) {
        my ($name, $xml) = @{$case};

        socketpair(my $reader, my $writer, AF_UNIX, SOCK_STREAM, PF_UNSPEC) || die("socketpair: $!");
        {
            local $SIG{__WARN__} = sub {};    # "Wide character in print"
            Net::EPP::Protocol->send_frame($writer, $xml);
        }
        close($writer);

        my $wire = do { local $/; <$reader> };
        is(unpack('N', $wire), length($wire), "the header matches the bytes sent for $name");
        is(substr($wire, 4), $bytes, "$name goes out as UTF-8");
    }
};

subtest 'a well-formed frame' => sub {
    my ($frame, $error) = read_frame(header(4 + length($XML)) . $XML);
    is($frame, $XML, 'is read whole');
    is($error, '', 'without an error');

    ($frame) = read_frame(map { substr(header(4 + length($XML)) . $XML, $_, 1) } (0 .. 3 + length($XML)));
    is($frame, $XML, 'is reassembled when it arrives one byte at a time');

    ($frame) = read_frame(substr(header(4 + length($XML)), 0, 2), substr(header(4 + length($XML)), 2) . $XML);
    is($frame, $XML, 'is reassembled when the header is split');
};

subtest 'a bad length header' => sub {
    my ($frame, $error) = read_frame(header(0));
    ok(!defined($frame), 'zero is refused');
    like($error, qr/bad frame length/, '... as a bad frame length');

    ($frame, $error) = read_frame(header(3) . 'abc');
    like($error, qr/bad frame length/, 'a length smaller than the header is refused');

    ($frame, $error) = read_frame(header(4));
    like($error, qr/Frame length is zero/, 'a frame with no XML is refused');

    ($frame, $error) = read_frame(header(0xFFFFFFFF));
    like($error, qr/exceeds $Net::EPP::Protocol::THRESHOLD/, 'a length over $THRESHOLD is refused');

    {
        local $Net::EPP::Protocol::THRESHOLD = 64;
        ($frame, $error) = read_frame(header(4 + length($XML)) . $XML);
        like($error, qr/which exceeds 64/, 'a lower $THRESHOLD applies to real frames');
    }
};

subtest 'the connection closes early' => sub {
    my ($frame, $error) = read_frame('');
    ok(!defined($frame), 'before the header: no frame');
    like($error, qr/connection closed/, '... and the error says why');

    ($frame, $error) = read_frame("\0\0");
    like($error, qr/connection closed/, 'part way through the header');

    ($frame, $error) = read_frame(header(4 + length($XML)) . substr($XML, 0, 20));
    ok(!defined($frame), 'part way through the XML: the partial XML is not returned');
    like($error, qr/Connection closed after 20 of ${\length($XML)} bytes/, '... and the error says how much arrived');

    ($frame, $error) = read_frame(header(4 + length($XML) + 100) . $XML);
    ok(!defined($frame), 'a header that promises more than arrives: no frame');
    like($error, qr/Connection closed after ${\length($XML)} of ${\(length($XML) + 100)} bytes/, '... and the error says so');
};

done_testing;
