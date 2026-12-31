import { useEffect, useState } from "preact/hooks";
import {
  type OidcSignInContext,
  type OidcSignInLink,
  oidcSignInLinks,
} from "../../../shared/oidc-sign-in";

export function OidcSignIn({
  pendingLogin,
  returnHash,
}: OidcSignInContext): preact.JSX.Element | null {
  const [links, setLinks] = useState<OidcSignInLink[]>([]);
  useEffect(() => {
    const abort = new AbortController();
    setLinks([]);
    void oidcSignInLinks(abort.signal, { pendingLogin, returnHash })
      .then((items) => {
        if (!abort.signal.aborted) setLinks(items);
      })
      .catch(() => {});
    return () => abort.abort();
  }, [pendingLogin, returnHash]);

  return links.length ? (
    <section aria-label="Identity providers">
      {links.map(({ href, name }) => (
        <p key={href}>
          <a href={href}>Sign in with {name}</a>
        </p>
      ))}
    </section>
  ) : null;
}
