import { type OidcSignInContext, type OidcSignInLink, oidcSignInLinks } from "@shared/oidc-sign-in";
import { createEffect, createSignal, For, type JSX, onCleanup, Show } from "solid-js";
import { ButtonLink } from "../ui/atoms";

export function OidcSignIn(props: OidcSignInContext): JSX.Element {
  const [links, setLinks] = createSignal<OidcSignInLink[]>([]);
  createEffect(() => {
    const abort = new AbortController();
    setLinks([]);
    void oidcSignInLinks(abort.signal, props)
      .then((items) => {
        if (!abort.signal.aborted) setLinks(items);
      })
      .catch(() => {});
    onCleanup(() => abort.abort());
  });

  return (
    <Show when={links().length > 0}>
      <div class="auth-form">
        <For each={links()}>
          {(link) => <ButtonLink href={link.href}>Sign in with {link.name}</ButtonLink>}
        </For>
      </div>
    </Show>
  );
}
