//! Hears the car's messages. It only reads: there is no function that sends on purpose.

use std::io;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

use crate::comfort::{CLIMATE, DRIVER, PASSENGER, WHEEL};

/// Messages that are read at once at most. A few come in each tenth of a second.
const AT_ONCE: usize = 64;

#[derive(Debug)]
pub struct Ear(OwnedFd);

fn size_of_val<T: ?Sized>(value: &T) -> libc::socklen_t {
    libc::socklen_t::try_from(std::mem::size_of_val(value)).unwrap_or_default()
}

fn checked(result: libc::c_int) -> io::Result<libc::c_int> {
    if result < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(result)
    }
}

impl Ear {
    /// Listens on all of the car's networks, to the messages about the seats and the wheel only.
    ///
    /// # Errors
    ///
    /// When the system has no such networks.
    pub fn open() -> io::Result<Self> {
        let kind = libc::SOCK_RAW | libc::SOCK_CLOEXEC | libc::SOCK_NONBLOCK;
        // The car marks some short numbers as long ones, so the mark itself does not count
        let filters = [CLIMATE, DRIVER, PASSENGER, WHEEL].map(|id| libc::can_filter {
            can_id: id,
            can_mask: libc::CAN_EFF_MASK | libc::CAN_RTR_FLAG,
        });
        // SAFETY: the calls get valid pointers with their sizes, and the socket is ours alone
        unsafe {
            let mut address: libc::sockaddr_can = std::mem::zeroed();
            address.can_family = libc::sa_family_t::try_from(libc::AF_CAN).unwrap_or_default();
            checked(libc::socket(libc::AF_CAN, kind, libc::CAN_RAW))
                .map(|socket| Self(OwnedFd::from_raw_fd(socket)))
                .and_then(|ear| {
                    checked(libc::setsockopt(
                        ear.0.as_raw_fd(),
                        libc::SOL_CAN_RAW,
                        libc::CAN_RAW_FILTER,
                        filters.as_ptr().cast(),
                        size_of_val(&filters),
                    ))
                    .and(Ok(ear))
                })
                .and_then(|ear| {
                    checked(libc::bind(
                        ear.0.as_raw_fd(),
                        (&raw const address).cast(),
                        size_of_val(&address),
                    ))
                    .and(Ok(ear))
                })
        }
    }

    fn next(&self) -> Option<(u32, [u8; 8])> {
        let mut message = [0; 16];
        // SAFETY: it writes at most the 16 bytes that are there
        let read = unsafe {
            libc::read(
                self.0.as_raw_fd(),
                message.as_mut_ptr().cast(),
                message.len(),
            )
        };
        let [a, b, c, d, _, _, _, _, data @ ..] = message;
        let id = u32::from_ne_bytes([a, b, c, d]) & libc::CAN_EFF_MASK;
        (read == 16).then_some((id, data))
    }

    /// What came in since the last time.
    #[must_use]
    pub fn heard(&self) -> Vec<(u32, [u8; 8])> {
        std::iter::from_fn(|| self.next()).take(AT_ONCE).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::testing::Network;

    #[test]
    fn hears_the_seats_and_nothing_else() {
        let network = Network::new();
        let ear = Ear::open().expect("an ear");
        assert_eq!(ear.heard(), []);
        network.send(0x123, [9; 8]);
        network.send(DRIVER, [1, 2, 3, 4, 5, 6, 7, 8]);
        network.send(WHEEL | libc::CAN_EFF_FLAG, [4; 8]);
        assert_eq!(
            ear.heard(),
            [(DRIVER, [1, 2, 3, 4, 5, 6, 7, 8]), (WHEEL, [4; 8])]
        );
        assert_eq!(ear.heard(), []);
    }

    #[test]
    fn a_call_that_failed_is_an_error() {
        assert!(checked(-1).is_err());
    }
}
