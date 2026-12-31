export interface Device {
  publicKeySpki: string;
  sign: (payload: string) => Promise<string>;
}

export async function createDevice(): Promise<Device> {
  const kp = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, [
    "sign",
    "verify",
  ]);
  const spki = await crypto.subtle.exportKey("spki", kp.publicKey);
  const publicKeySpki = Buffer.from(spki).toString("base64url");
  return {
    publicKeySpki,
    sign: async (payload: string): Promise<string> => {
      const sig = await crypto.subtle.sign(
        { name: "ECDSA", hash: "SHA-256" },
        kp.privateKey,
        new TextEncoder().encode(payload),
      );
      return Buffer.from(sig).toString("base64url");
    },
  };
}
