#!/usr/bin/perl
# Writes a macOS local account record (the file macOS keeps in /var/db/dslocal/nodes/Default/users) for an
# administrator, with the password stored the way macOS stores it: salted PBKDF2-HMAC-SHA512. The password itself is
# read from standard input and never written anywhere.
#
#   printf '%s' "$password" | perl user-record.pl <short name> <full name> > name.plist
#
# Uses only modules that come with macOS.
use strict; use warnings;
use Digest::SHA qw(hmac_sha512);
use MIME::Base64 qw(encode_base64);

my ($short, $full) = @ARGV;
die "usage: user-record.pl <short name> <full name>\n" unless defined $full;
die "the short name must be lower-case letters, digits, '.', '_' or '-', starting with a letter, at most 31 long\n"
  unless $short =~ /\A[a-z][a-z0-9._-]{0,30}\z/;
die "\"$short\" is a name macOS uses itself\n" if $short =~ /\A(root|daemon|nobody|admin|staff|wheel|guest)\z/;
my $pw = do { local $/; <STDIN> };
die "the password is empty\n" unless defined $pw && length $pw;

sub random { my $n = shift; open my $r, '<', '/dev/urandom' or die; read($r, my $b, $n) == $n or die; $b }
sub pbkdf2 {   # RFC 8018, HMAC-SHA512
  my ($p, $salt, $iter, $len) = @_;
  my $out = '';
  for (my $i = 1; length($out) < $len; $i++) {
    my $u = hmac_sha512($salt . pack('N', $i), $p); my $t = $u;
    for (2 .. $iter) { $u = hmac_sha512($u, $p); $t ^= $u }
    $out .= $t;
  }
  substr($out, 0, $len);
}
if (($ENV{USER_RECORD_SELFTEST} // '') eq '1') {   # prints the key for fixed inputs, to compare with another implementation
  print unpack('H*', pbkdf2($pw, 'salt' x 8, 1000, 128)), "\n"; exit 0;
}

my $salt = random(32); my $iter = 45000 + unpack('n', random(2)) % 10000;
my $entropy = pbkdf2($pw, $salt, $iter, 128);
sub b64 { my $s = encode_base64($_[0], ''); $s }
my $shadow = <<"X";
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>SALTED-SHA512-PBKDF2</key><dict>
<key>entropy</key><data>@{[b64($entropy)]}</data>
<key>iterations</key><integer>$iter</integer>
<key>salt</key><data>@{[b64($salt)]}</data>
</dict></dict></plist>
X
# macOS keeps the hash as a binary property list inside the record
my $tmp = "/tmp/user-record.$$.plist";
open my $t, '>', $tmp or die; print $t $shadow; close $t;
system('/usr/bin/plutil', '-convert', 'binary1', $tmp) == 0 or die "plutil failed\n";
open $t, '<', $tmp or die; binmode $t; my $bin = do { local $/; <$t> }; close $t; unlink $tmp;

my $uuid = uc `/usr/bin/uuidgen`; chomp $uuid;
(my $fullx = $full) =~ s/&/&amp;/g; $fullx =~ s/</&lt;/g; $fullx =~ s/>/&gt;/g;
sub one { "<array><string>$_[0]</string></array>" }
print <<"X";
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>ShadowHashData</key><array><data>@{[b64($bin)]}</data></array>
<key>authentication_authority</key>@{[one(';ShadowHash;HASHLIST:&lt;SALTED-SHA512-PBKDF2&gt;')]}
<key>generateduid</key>@{[one($uuid)]}
<key>gid</key>@{[one(20)]}
<key>home</key>@{[one("/Users/$short")]}
<key>name</key>@{[one($short)]}
<key>passwd</key>@{[one('********')]}
<key>realname</key>@{[one($fullx)]}
<key>shell</key>@{[one('/bin/zsh')]}
<key>uid</key>@{[one(501)]}
</dict></plist>
X
