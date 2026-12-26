const maximumTokens = 32;
const maximumTokenConfigLength = maximumTokens * 101;
const entry = /^([a-z][a-z0-9_-]{0,31}):([a-f0-9]{64}):([1-9][0-9]?)$/;

export const sponsoredTokenFormat = /^[a-f0-9]{64}$/;

/** Read a bounded roster of named SHA-256 digests, never the guest tokens. */
export function parseSponsoredAccess(access, roster, ownerDigest) {
  if ((access === '' || access === 'disabled') && roster === '') return [];
  if (access !== 'authorized' || typeof roster !== 'string' || roster.length === 0 || roster.length > maximumTokenConfigLength) {
    throw new Error('Sponsored research requires explicit authorization and a valid token roster.');
  }
  const rows = roster.split(',');
  if (rows.length > maximumTokens) throw new Error('Too many sponsored research tokens.');
  const names = new Set(), digests = new Set([ownerDigest.toString('hex')]);
  return rows.map(row => {
    const parts = entry.exec(row);
    if (!parts || parts[0] !== row) throw new Error('Invalid sponsored research token entry.');
    const [, name, hex, requestedLimit] = parts;
    const requestsPerMinute = Number(requestedLimit);
    if (name === 'owner' || names.has(name) || digests.has(hex) || requestsPerMinute > 60) {
      throw new Error('Sponsored research token identities and digests must be unique and limits must be 1–60.');
    }
    names.add(name);
    digests.add(hex);
    return { name, hash: Buffer.from(hex, 'hex'), requestsPerMinute };
  });
}
