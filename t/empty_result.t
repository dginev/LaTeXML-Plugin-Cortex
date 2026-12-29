use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Archive::Zip qw(:ERROR_CODES);

# Run the worker loop with no sockets, converter processes or real sleeps.
my (@sleeps, @frames);
BEGIN {
  $INC{"$_.pm"} = __FILE__ for qw(ZMQ/LibZMQ3 ZMQ/Constants Proc/ProcessTable LaTeXML LaTeXML/Common/Config);
  *CORE::GLOBAL::readpipe = sub { return $_[0] =~ /^df / ? ('0 ' x 10) . '4000000' : (); };
  *CORE::GLOBAL::sleep = sub { die "unexpected sleep" if @sleeps > 5; push @sleeps, [scalar @frames, $_[0]]; };
}
use constant {
  ZMQ_DEALER => 1, ZMQ_PUSH => 2, ZMQ_SNDMORE => 3, ZMQ_DONTWAIT => 4,
  ZMQ_RCVMORE => 5, ZMQ_IDENTITY => 6, ZMQ_LINGER => 7 };
local $ENV{CORTEX_RETRYABLE_REPORTS};
delete $ENV{CORTEX_RETRYABLE_REPORTS};
my @jobs = ([undef, ''], [undef, undef], [1, ''], [1, undef], [1, 'stat error'], [1, "existing\0bytes"]);
sub zmq_ctx_new {
  no warnings qw(once redefine);
  *main::convert = sub {
    my ($id, $input, $path) = @_;
    my $output = shift(@jobs)->[1];
    return unlink $path unless defined $output;
    if ($output eq 'stat error') {
      unlink $path or die $!;
      symlink($path, $path) or die $!;    # stat fails with ELOOP
      return;
    }
    open(my $fh, '>', $path) or die $!;
    print $fh $output;
    close $fh or die $!;
  };
}
sub zmq_socket { return $_[1]; }
sub zmq_setsockopt { }
sub zmq_connect { return 0; }
sub zmq_msg_init { }
sub zmq_msg_recv { return 2; }
sub zmq_msg_data { return '42'; }
sub zmq_sendmsg {
  my ($socket, $data, $flags) = @_;
  if ($socket == ZMQ_DEALER) {
    die "done\n" unless @jobs;
    $ENV{CORTEX_RETRYABLE_REPORTS} = $jobs[0][0] if defined $jobs[0][0];
    return;
  }
  push @frames, [$data, $flags || 0];
}
sub zmq_send { zmq_sendmsg($_[0], $_[1], $_[3]); }

local @ARGV = qw(localhost 1 2 test worker);
local $ENV{TMPDIR} = tempdir(CLEANUP => 1);
local $ENV{MAGICK_TMPDIR} = $ENV{TMPDIR};
my $log;
{
  local *STDERR;
  open STDERR, '>', \$log or die $!;
  do './bin/latexml_worker';
}
is($@, "done\n", 'finished all jobs');
is_deeply(\@sleeps, [map { [4 * $_, 60] } 1 .. 5], 'throttle after each failed job');
my $empty = 'did not return data to sink';
my $missing = 'produced no conversion output';
is_deeply([$log =~ /worker job \d+\) (.*?), throttling/g],
  [$empty, $empty, $missing, $missing, $empty], 'diagnostic replies distinguish missing output from empty frames');
is(scalar @frames, 24, 'one four-frame reply per job');

sub next_body {
  my @header = splice @frames, 0, 3;
  is_deeply(\@header, [map { [$_, ZMQ_SNDMORE] } qw(worker test 42)], 'reply header');
  my $body = shift @frames;
  is($body->[1], 0, 'final frame');
  return $body->[0];
}

is(next_body(), '', 'default keeps empty output retryable on older dispatchers');
is(next_body(), '', 'default keeps missing output retryable on older dispatchers');
for (1 .. 2) {
  my $bytes = next_body();
  ok(length $bytes, 'failure archive returned') or next;
  open(my $fh, '<', \$bytes) or die $!;
  my $zip = Archive::Zip->new();
  is($zip->readFromFileHandle($fh), AZ_OK, 'readable ZIP');
  is($zip->contents('cortex.log'), "Info:cortex:retryable conversion:unknown\n"
    . "Fatal:conversion:unknown No conversion output\nStatus:conversion:3\n", 'retryable failure');
}
is(next_body(), '', 'stat errors retain the infrastructure retry path');
is(next_body(), "existing\0bytes", 'nonempty output passed through');
done_testing;
