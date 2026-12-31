use strict;
use warnings;

use Digest::MD5 qw(md5_hex);
use File::Temp ();
use Test::More;

use Audio::Scan ();

# Tests for files and durations which don't fit in 32 bits. The files are
# sparse: up to 48GB in size, but they only use about 2MB of disk space.

BEGIN {
    require Config;
    plan skip_all => 'needs 64-bit integers' if ~0 == 0xFFFFFFFF;
    plan skip_all => 'needs sparse files' if $^O =~ /MSWin32|cygwin/;
	plan skip_all => 'needs large file support' if $Config::Config{lseeksize} < 8;
}

use constant BLOCKSIZE => 16384;
use constant RATE      => 96000;
use constant HEADER    => 42;       # size of 'fLaC' and STREAMINFO

sub crc8 {
    my $crc = 0;
    for my $byte ( unpack 'C*', shift ) {
        $crc ^= $byte;
        $crc = $crc & 0x80 ? ( ( $crc << 1 ) ^ 0x07 ) & 0xFF : $crc << 1 for 1 .. 8;
    }
    return chr $crc;
}

# Header of a frame with 16384 samples, 96kHz, 2 channels, 24 bit
sub frame_header {
    my $utf8 = chr shift;
    utf8::encode($utf8);

    my $header = "\xFF\xF8\xEB\x1C$utf8";
    return $header . crc8($header);
}

sub tmpfile {
    my ( $suffix, $size ) = @_;

    my $fh = File::Temp->new( SUFFIX => $suffix );
    binmode $fh;
    truncate( $fh, $size ) or return;
    return $fh;
}

sub put {
    my ( $fh, $offset, $data ) = @_;
    seek $fh, $offset, 0;
    print $fh $data;
}

# A FLAC file with frames of a fixed size. Only frames within 40 of a target exist
# in files with many frames, everything else is a gap the search has to cope with.
sub flac {
    my (%args) = @_;

    my ( $frames, $size ) = @args{qw(frames size)};
    my $fh = tmpfile( '.flac', HEADER + $frames * $size ) or return;

    put( $fh, 0, 'fLaC' . pack( 'CCn', 0x80, 0, 34 )
          . pack( 'nn', BLOCKSIZE, BLOCKSIZE ) . "\0\0\0"
          . substr( pack( 'N', $args{unknown_size} ? 0 : $size ), 1 )
          . pack( 'Q>', ( RATE << 44 ) | ( 1 << 41 ) | ( 23 << 36 ) | ( $frames * BLOCKSIZE ) )
          . "\0" x 16 );

    my %exists = map { $_ => 1 } $frames <= 1000 ? 0 .. $frames - 1 : map { $_ - 40 .. $_ + 40 } @{ $args{targets} };
    for my $n ( grep { $_ >= 0 && $_ < $frames } keys %exists ) {
        put( $fh, HEADER + $n * $size, frame_header($n) );
    }

    # Audio data which looks like a frame header
    for my $fake ( @{ $args{fake} || [] } ) {
        put( $fh, HEADER + $fake->{after} * $size + 5000, $fake->{data} );
    }

    $fh->flush;
    return $fh;
}

sub find_ok {
    my ( $name, %args ) = @_;

  SKIP: {
        my $file = flac(%args) or skip "$name: can't create large file: $!", scalar @{ $args{targets} };

        for my $target ( @{ $args{targets} } ) {

            # the middle of the frame
            my $ms = int( ( $target + 0.5 ) * BLOCKSIZE / RATE * 1000 );

            open my $fh, '<', $file->filename or die $!;
            binmode $fh;
            is( Audio::Scan->find_frame_fh( flac => $fh, $ms ), HEADER + $target * $args{size}, "$name: frame $target ok" );
            close $fh;
        }

        return $file;
    }

    return;
}

# More than 2^32 samples (from frame 262144), but less than 2^32 bytes
find_ok( 'long file', frames => 300_000, size => 3000, targets => [ 1000, 262_143, 262_144, 262_145, 290_000 ] );

# samples * bytes is more than 2^64, but less than 2^32 samples
find_ok( 'big file', frames => 250_000, size => 60_000, targets => [ 1000, 60_000, 90_000, 150_000, 200_000, 249_998 ] );

# Both: 38 hours, 48GB
my $file = find_ok( 'huge file', frames => 800_000, size => 60_000, targets => [ 170, 30_000, 100_000, 300_000, 524_288, 799_998 ] );

SKIP: {
    skip "can't create large file", 2 if !$file;

    my $info = Audio::Scan->scan( $file->filename )->{info};
    is( $info->{audio_size}, 800_000 * 60_000, 'Audio size of huge file ok' );
    is( int( $info->{bitrate} / 1000 ), int( 60_000 * 8 * RATE / BLOCKSIZE / 1000 ), 'Bitrate of huge file ok' );
}

# Audio data which passes for a frame header, right in front of the target. This
# doesn't need a large file, but it takes one to make this likely to happen.
find_ok(
    'false frame header, wrong number',
    frames => 1000, size => 60_000, targets => [500],
    fake => [ { after => 499, data => frame_header(5) } ],
);

{
    # same, but this one's number would be right: only the format (44.1kHz, 16 bit) tells
    my $header = "\xFF\xF8\xE9\x18\xC7\xB4";
    find_ok(
        'false frame header, wrong format',
        frames => 1000, size => 60_000, targets => [500],
        fake => [ { after => 498, data => $header . crc8($header) } ],
    );
}

# Encoders don't have to provide the maximum frame size
find_ok( 'unknown frame size', frames => 1000, size => 60_000, unknown_size => 1, targets => [ 1, 500, 998 ] );

# audio_md5 is calculated from the middle of the file
SKIP: {
    my $size = 3_000_000_000;
    my $wav = tmpfile( '.wav', 44 + $size ) or skip "can't create large file: $!", 1;

    put( $wav, 0, 'RIFF' . pack( 'V', 36 + $size ) . 'WAVEfmt ' . pack( 'VvvVVvv', 16, 1, 2, 96000, 576000, 6, 24 ) . 'data' . pack( 'V', $size ) );
    put( $wav, 44 + $size / 2 - 500, 'x' x 1000 );
    $wav->flush;

    my $info = Audio::Scan->scan( $wav->filename, { md5_size => 1000 } )->{info};
    is( $info->{audio_md5}, md5_hex( 'x' x 1000 ), 'MD5 of large file ok' );
}

done_testing();
