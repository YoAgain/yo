pub(crate) use oyip::seal::aead::open;

pub(crate) fn seal(key: &[u8; 32], aad: &[u8], plain: &[u8]) -> Vec<u8> {
    oyip::seal::aead::seal(key, aad, plain, crate::identity::random())
}
