//! Minimal `ipaddress` equivalents: strict networks, containment, overlap and Python 3.13's `is_global`.
use std::fmt;
use std::net::{IpAddr, Ipv6Addr};
use std::str::FromStr;

use crate::error::{Error, Result};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Net {
    pub addr: IpAddr,
    pub prefix: u8,
}

fn bits(ip: IpAddr) -> (u128, u8) {
    match ip {
        IpAddr::V4(a) => (u32::from(a) as u128, 32),
        IpAddr::V6(a) => (u128::from(a), 128),
    }
}

impl Net {
    /// `ipaddress.ip_network(text)` with strict=True: "a.b.c.d", "a.b.c.d/n", IPv6 likewise.
    pub fn parse(text: &str) -> Result<Net> {
        let (addr, prefix) = match text.split_once('/') {
            Some((a, p)) => (a, Some(p)),
            None => (text, None),
        };
        let addr = IpAddr::from_str(addr).map_err(|_| Error::value("invalid network"))?;
        let width = if addr.is_ipv4() { 32 } else { 128 };
        let prefix = match prefix {
            None => width,
            Some(p) if !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()) && p.len() <= 3 => {
                let n: u8 = p.parse().map_err(|_| Error::value("invalid prefix"))?;
                if n > width { return Err(Error::value("invalid prefix")); }
                n
            }
            Some(_) => return Err(Error::value("invalid prefix")),
        };
        let net = Net { addr, prefix };
        let (v, _) = bits(addr);
        if v & !net.mask() != 0 {
            return Err(Error::value("host bits set"));
        }
        Ok(net)
    }

    fn mask(&self) -> u128 {
        let (_, width) = bits(self.addr);
        if self.prefix == 0 { 0 } else {
            let all: u128 = if width == 32 { u32::MAX as u128 } else { u128::MAX };
            (all >> (width - self.prefix)) << (width - self.prefix) & all
        }
    }

    fn range(&self) -> (u128, u128) {
        let (v, width) = bits(self.addr);
        let all: u128 = if width == 32 { u32::MAX as u128 } else { u128::MAX };
        (v, v | (!self.mask() & all))
    }

    pub fn contains(&self, ip: IpAddr) -> bool {
        if ip.is_ipv4() != self.addr.is_ipv4() { return false; }
        let (lo, hi) = self.range();
        let (v, _) = bits(ip);
        lo <= v && v <= hi
    }

    pub fn overlaps(&self, other: &Net) -> bool {
        if self.addr.is_ipv4() != other.addr.is_ipv4() { return false; }
        let (a, b) = self.range();
        let (c, d) = other.range();
        a <= d && c <= b
    }

    pub fn prefixlen(&self) -> u8 { self.prefix }
}

impl fmt::Display for Net {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result { write!(f, "{}/{}", self.addr, self.prefix) }
}

/// Networks Python 3.13 treats as private (IPv4 ones are all inside BYPASS, see policy::public).
const V6_PRIVATE: &[&str] = &[
    "::1/128", "::/128", "::ffff:0:0/96", "64:ff9b:1::/48", "100::/64", "2001::/23", "2001:db8::/32",
    "2002::/16", "3fff::/20", "fc00::/7", "fe80::/10",
];
const V6_PRIVATE_EXCEPTIONS: &[&str] = &[
    "2001:1::1/128", "2001:1::2/128", "2001:3::/32", "2001:4:112::/48", "2001:20::/28", "2001:30::/28",
];
const V4_PRIVATE: &[&str] = &[
    "0.0.0.0/8", "10.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24",
    "192.0.0.170/31", "192.0.2.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
    "203.0.113.0/24", "240.0.0.0/4", "255.255.255.255/32",
];
const V4_PRIVATE_EXCEPTIONS: &[&str] = &["192.0.0.9/32", "192.0.0.10/32"];

fn in_any(ip: IpAddr, list: &[&str]) -> bool { list.iter().any(|n| Net::parse(n).unwrap().contains(ip)) }

/// Python's `ip_address(x).is_global` (3.13 semantics).
pub fn is_global(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(_) => {
            let private = in_any(ip, V4_PRIVATE) && !in_any(ip, V4_PRIVATE_EXCEPTIONS);
            !Net::parse("100.64.0.0/10").unwrap().contains(ip) && !private
        }
        IpAddr::V6(a) => {
            if let Some(v4) = ipv4_mapped(a) {
                return is_global(IpAddr::V4(v4));
            }
            !(in_any(ip, V6_PRIVATE) && !in_any(ip, V6_PRIVATE_EXCEPTIONS))
        }
    }
}

fn ipv4_mapped(a: Ipv6Addr) -> Option<std::net::Ipv4Addr> {
    let s = a.segments();
    if s[..5] == [0, 0, 0, 0, 0] && s[5] == 0xffff { Some(a.to_ipv4_mapped()?) } else { None }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strict_networks() {
        assert_eq!(Net::parse("93.184.215.0/24").unwrap().prefixlen(), 24);
        assert!(Net::parse("93.184.215.1/24").is_err());
        assert!(Net::parse("1.2.3.4").unwrap().contains("1.2.3.4".parse().unwrap()));
        let a = Net::parse("10.0.0.0/8").unwrap();
        assert!(a.overlaps(&Net::parse("10.1.0.0/16").unwrap()));
        assert!(!a.overlaps(&Net::parse("11.0.0.0/8").unwrap()));
        assert!(!a.overlaps(&Net::parse("::/0").unwrap()));
        assert!(Net::parse("0.0.0.0/0").unwrap().contains("8.8.8.8".parse().unwrap()));
    }
}
