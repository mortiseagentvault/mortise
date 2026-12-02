import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { toHex, type Hex } from "viem";
import { encodePasskeySignature, type RootKeySigner, type RootMember } from "@mortiseagentvault/sdk";

const P256_N = 0xffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551n;

/**
 * A software passkey that signs WebAuthn assertions as an authenticator would. `highS` hands the SDK the
 * high-s form of each signature, and `origin` may hold non-ASCII text placed before the challenge, so both
 * normalisation paths of encodePasskeySignature are exercised.
 */
export function softPasskey(index: number, opts: { highS?: boolean; origin?: string } = {}): { member: RootMember; signer: RootKeySigner } {
  const { privateKey, publicKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" });
  const member: RootMember = { type: "passkey", x: toHex(Buffer.from(jwk.x!, "base64url")), y: toHex(Buffer.from(jwk.y!, "base64url")) };
  const origin = opts.origin ?? "https://mortiseagentvault.xyz";
  const signer: RootKeySigner = {
    index,
    async sign(hash: Hex) {
      const challenge = Buffer.from(hash.slice(2), "hex").toString("base64url");
      // Origin first, so a multi-byte character sits before the challenge.
      const clientDataJSON = `{"type":"webauthn.get","origin":"${origin}","challenge":"${challenge}","crossOrigin":false}`;
      const authenticatorData = Buffer.concat([createHash("sha256").update("mortiseagentvault.xyz").digest(), Buffer.from([0x05, 0, 0, 0, 0])]);
      const message = Buffer.concat([authenticatorData, createHash("sha256").update(clientDataJSON).digest()]);
      const raw = sign("sha256", message, { key: privateKey, dsaEncoding: "ieee-p1363" });
      let s = BigInt(toHex(raw.subarray(32)));
      if (opts.highS && s <= P256_N / 2n) s = P256_N - s;
      return encodePasskeySignature({ authenticatorData: toHex(authenticatorData), clientDataJSON, r: BigInt(toHex(raw.subarray(0, 32))), s });
    },
  };
  return { member, signer };
}
