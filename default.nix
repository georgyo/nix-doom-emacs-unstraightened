# Copyright 2024 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

{
  # DOOMDIR / Doom private directory / module.
  doomDir,
  # Default DOOMLOCALDIR (use something like ~/.local/share/doom).
  doomLocalDir,
  # Doom source tree.
  doomSource,
  # Doom modules source tree.
  doomModules,
  # Emacs package to build against.
  emacs,
  # Name of doom profile to use. Empty string to disable profile early in startup.
  profileName ? "nix",
  # Use fetchTree instead of fetchGit for package fetches.
  #
  # Deprecated: fetchTree is now used automatically whenever the Nix evaluator
  # supports it, so setting this should no longer be necessary. Setting it to
  # false forces the legacy fetchGit code path (only useful as an escape hatch
  # if fetchTree fetches break).
  # Note the getFlake check: Nix 2.4-2.18 and Lix before 2.93 register
  # fetchTree in builtins even with flakes disabled, but error out when it is
  # called. getFlake is only visible when the flakes feature is actually
  # enabled (which implies a callable fetchTree on every such evaluator).
  experimentalFetchTree ? ((builtins ? fetchTree) && (builtins ? getFlake)),
  # Path to a JSON file mapping package names to { url, rev, submodules, hash },
  # as written by the `generateFetchHashes` passthru script. When set, packages
  # with a matching entry are fetched with nixpkgs's fetchgit (a fixed-output
  # derivation, fetched at build time) instead of an eval-time fetcher
  # (fetchTree / fetchGit). Packages without a valid entry fall back to the
  # eval-time fetcher (or fail if strictFetchHashes is set).
  fetchHashes ? null,
  # Fail evaluation instead of falling back to an eval-time fetcher when
  # fetchHashes is set but has no valid entry for a package.
  strictFetchHashes ? false,
  # Extra emacs packages from nixpkgs
  extraPackages ? epkgs: [ ],
  # Extra packages to add to $PATH
  extraBinPackages ? [
    git
    fd
    ripgrep
  ],
  # Args to pass to `doom +org tangle`.
  tangleArgs ? null,
  # Passed to overrideScope (see https://nixos.org/manual/nixpkgs/stable/#sec-emacs-config).
  emacsPackageOverrides ? (eself: esuper: { }),
  # True to build lsp-mode and dependant packages with LSP_USE_PLISTS set.
  lspUsePlists ? true,

  callPackage,
  callPackages,
  fd,
  fetchgit,
  git,
  jq,
  nix-prefetch-git,
  ripgrep,
  emacsPackagesFor,
  lib,
  runCommandLocal,
  runtimeShell,
  makeBinaryWrapper,
  stdenv,
  stdenvNoCC,
  symlinkJoin,
  toInit,
  writeShellApplication,
  writeText,
  writeTextDir,
}:
let
  inherit (import ./fetch-overrides.nix) extraFiles extraPins extraUrls;

  fetchLock = if fetchHashes == null then { } else lib.importJSON fetchHashes;

  # fetchTree is preferred: it fetches forge-generated tarballs where possible
  # (faster than git clones, and not affected by fetchGit breakage like
  # https://github.com/marienz/nix-doom-emacs-unstraightened/issues/14).
  # fetchGit is kept only for evaluators that cannot use fetchTree. Mirrors the
  # experimentalFetchTree default (see the comment there for the getFlake check).
  fetchTreeUsable = (builtins ? fetchTree) && (builtins ? getFlake);

  useFetchTree =
    lib.warnIf (!experimentalFetchTree && fetchTreeUsable)
      "nix-doom-emacs-unstraightened: experimentalFetchTree = false forces the deprecated fetchGit code path. This escape hatch will be removed in the future: please report whatever made you set it."
      (
        lib.throwIfNot (experimentalFetchTree -> (builtins ? fetchTree))
          "nix-doom-emacs-unstraightened: this Nix evaluator does not support fetchTree. Enable the \"flakes\" experimental feature (or \"fetch-tree\" on Nix 2.19+; Lix only has \"flakes\"), or upgrade Nix."
          experimentalFetchTree
      );

  nonEmptyProfileName = if profileName != "" then profileName else "nix";

  tangleInit = writeTextDir "init.el" (
    toInit lib {
      lang.org = true;
    }
  );
  tangleDoomDir = symlinkJoin {
    name = "tangle-doomdir";
    paths = [
      tangleInit
      doomModules
    ];
  };

  # Preprocess DOOMDIR with `doom +org tangle` if requested.
  doomDir' =
    if tangleArgs != null then
      runCommandLocal "tangled-doomdir"
        {
          inherit
            tangleArgs
            doomDir
            doomSource
            runtimeShell
            ;
          EMACS = lib.getExe emacs;
          DOOMDIR = tangleDoomDir;
          # Enable this to troubleshoot failures at this step.
          #DEBUG = "1";
        }
        ''
          mkdir $out doomlocaldir
          export DOOMLOCALDIR=$PWD/doomlocaldir
          cd $out
          ln -s $doomDir/* ./
          $runtimeShell $doomSource/bin/doom +org tangle $tangleArgs
        ''
    else
      doomDir;

  # Step 1: determine which Emacs packages to pull in.
  #
  # Inputs: Doom, original DOOMDIR (only init.el and packages.el are used).
  # Outputs:
  # - Packages Doom normally loads using Straight (as json)
  # - modified packages.el that claims all packages are system-installed
  #
  # Uses Doom's CLI framework, which does not require anything else is installed
  # (not even straight).

  # Force local build in case the user init.el does something weird and to avoid a roundtrip.
  doomIntermediates = callPackage ./build-helpers/doomscript.nix {
    name = "doom-intermediates";
    inherit doomSource emacs;
    extraArgs = {
      DOOMDIR = "${doomDir'}";
    };
    script = ./build-helpers/dump;
    scriptArgs = "-m ${doomModules} -o $out";
  };

  doomPackageSet = lib.importJSON "${doomIntermediates}/packages.json";

  # Step 2: override Emacs packages to respect Doom's pins (and add/fix packages).
  doomEmacsPackages = lib.foldl' (p: p.overrideScope) (emacsPackagesFor emacs) [
    (eself: esuper: callPackages ./elisp-packages-early.nix { inherit esuper eself; })
    (
      eself: esuper:
      let
        # If multiple packages are built from the same repository, straight.el pins the repository
        # if only one of them is pinned. Doom relies on this behavior, so try to do the same.
        #
        # We need to do this for dependencies that are not in doomPackageSet. But we don't collect
        # all extra pins here, as that would involve pulling the repository from all packages in
        # esuper. Instead we map repositories to pins, and then do the rest of the work in
        # makePackage.

        # TODO: refactor url determination out of makePackage, use here?
        # Probably best done at the same time as the codeberg TODO in fetch-overrides.nix.
        repoToPin =
          let
            # Not unique, but that's ok as this is only used with genAttrs.
            packageNames = lib.attrNames doomPackageSet;
            packageToRepo = lib.genAttrs packageNames (name: esuper.${name}.src.gitRepoUrl or null);
            repoToPackages = lib.zipAttrs (lib.mapAttrsToList (name: repo: { ${repo} = name; }) packageToRepo);
            packageToPin = lib.mapAttrs (name: p: extraPins.${name} or p.pin or null) doomPackageSet;
            repoToPins = lib.mapAttrs (
              name: packages: lib.unique (lib.filter (p: p != null) (map (p: packageToPin.${p}) packages))
            ) repoToPackages;
          in
          lib.mapAttrs (
            name: pins:
            assert lib.assertMsg ((lib.length pins) <= 1) ''
              ${name}:
                used by ${lib.concatStringsSep ", " repoToPackages.${name}}
                pinned to different versions ${lib.concatStringsSep ", " pins}

              nix-doom-emacs-unstraightened assumes these packages would use the same repo
              when Doom Emacs builds them using straight.el, meaning this would not work.

              If that assumption is correct, this is a bug in Doom Emacs.

              If that assumption is not correct, this is a bug in Unstraightened.

              If unsure, report this as a bug in Unstraightened.'';
            lib.findFirst (lib.const true) null pins
          ) repoToPins;

        # We want to override `version` along with `src` to avoid spurious
        # rebuilds on version bumps in emacs-overlay of packages Doom has
        # pinned.
        #
        # The elisp manual says we need a version `version-to-list` can parse,
        # which means it must start with a number and cannot contain the actual
        # commit ID. We start with a large integer in case package.el starts
        # version-checking dependencies (it currently does not but a comment in
        # the code says it should). Additionally, `(package-version-join
        # (version-to-list v))` must roundtrip to avoid elpa2nix failing with
        # "Package does not untar cleanly".
        #
        # Additionally, we currently need this version to be recognized by
        # https://github.com/NixOS/nixpkgs/blob/26b2bef8b3c73a0931af73d902af2d806588f6bb/pkgs/applications/editors/emacs/build-support/elpa2nix.el#L4-L12
        # That means we need a digit after "snapshot".
        snapshotVersion = "9999snapshot1";

        makePackage =
          name: p:
          assert lib.asserts.assertEachOneOf "keys for ${name}" (lib.attrNames p) [
            "modules"
            "recipe"
            "pin"
            "type"
            "env" # ignored. Used by doom for LSP_USE_PLISTS: revisit if its use spreads.
            "freeze" # ignored. Used by doom to exclude packages from automated bumps.
          ];
          assert
            (p ? type)
            -> lib.asserts.assertOneOf "type of ${name}" p.type [
              "core"
              "built-in"
            ];
          let
            # We're called for all attributes of esuper (to check if they're a package pinned via
            # repoToPin). Some of those attributes are null. So we cannot use `esuper.${name} or
            # null`, we need to explicitly check for presence.
            hasOrigEPkg = esuper ? ${name};
            origEPkg = esuper.${name};
            pin =
              extraPins.${name} or p.pin or (
                # Don't use `url`: this needs to be in sync with repoToPin above.
                # (If we remap ELPA packages to emacs-straight here but not above, it breaks...)
                let
                  repo = esuper.${name}.src.gitRepoUrl or null;
                in
                if repo != null then repoToPin.${repo} or null else null
              );
            files = p.recipe.files or extraFiles.${name} or null;
            # We have to specialcase ELPA packages pinned by Doom: Straight mirrors /
            # repackages them. Doom's pins assume that mirror is used (so we have to
            # use it), and replacing the source in nixpkgs's derivation will not work
            # (it assumes it gets a tarball as input).

            # TODO: check notmuch works correctly without notmuch-version.el

            isElpa =
              hasOrigEPkg
              && (
                origEPkg == esuper.elpaPackages.${name} or null || origEPkg == esuper.nongnuPackages.${name} or null
              );
            epkg =
              if hasOrigEPkg && (pin != null -> !isElpa) then
                origEPkg
              else
                assert lib.assertMsg (isElpa || (p ? recipe) || extraUrls ? ${name}) ''
                  nix-doom-emacs-unstraightened: ${name}: unable to derive repository URL:
                  - no recipe provided
                  - not an ELPA package
                  - not in Unstraightened's fetch-overrides.nix

                  If this is a custom `package!` entry in packages.el, add a `:recipe`.
                '';
                # Assume we can safely ignore (pre-)build unless we're actually
                # building our own package.

                # HACK: ignore these checks for org, which elisp-packages-late fixes up.
                # (Generalize this if we ever need the same treatment for other packages.)
                assert lib.assertMsg (name != "org" -> !(p ? recipe.pre-build)) "${name}: pre-build not supported";
                assert lib.assertMsg (name != "org" -> !(p ? recipe.build)) "${name}: build not supported";
                assert lib.assertMsg (pin != null) ''
                  nix-doom-emacs-unstraightened: ${name}: not in nixpkgs or emacs-overlay, not pinned.
                  All packages must be pinned so they can be fetched deterministically.

                  If this is a custom `package!` entry in your packages.el, add a `:pin`.
                  If it is a `package!` in Doom, add an entry to Unstraightened's fetch-overrides.nix.
                '';

                # This uses melpaBuild instead of trivialBuild to end up with
                # something package.el understands as satisfying dependencies.
                # This is necessary if we're replacing a pinned ELPA dependency
                # of an unpinned ELPA package.
                (esuper.melpaBuild {
                  pname = name;
                  # melpaBuild requires we set `version` and `commit` here
                  # (leaving `version` unset until overrideAttrs below does not
                  # work).
                  version = snapshotVersion;
                  meta = {
                    description = "trivial build for doom-emacs";
                  };
                  inherit files;
                  # TODO: refactor out the recursive call to makePackage.
                  # (Currently needed for dependencies on packages not in epkgs or doom.)
                  packageRequires = map (name: eself.${name} or (makePackage name { })) reqlist;
                }).overrideAttrs
                  (prev: {
                    # We only depend on this during evaluation. Force a dependency so it does not
                    # get garbage-collected, which slows down subsequent evaluation.
                    inherit reqfile;
                    postInstall = (prev.postInstall or "") + ''
                      mkdir -p $out/nix-support
                      ln -s $reqfile $out/nix-support/unstraightened-dependencies.json
                    '';
                  });
            # nixpkgs uses fetchZip for these, so epkg.src.gitRepoUrl is unset.
            # Derive the repo URL from the archive name, which will look like
            # https://codeberg.org/rwv/android-mode/archive/67f7c0d7d37605efc7f055b76d731556861c3eb9.tar.gz
            codeberg = lib.strings.match "(https://codeberg.org/[^/]+/[^/]+)/.*" (epkg.src.url or "");
            url =
              # Build a canonical fetch URL from the recipe host/repo when possible.
              #
              # - GitHub recipes use "owner/repo" (optionally with .git); we prefix with github host.
              # - SourceHut recipes use "~owner/repo"; we prefix with git.sr.ht host.
              # - Codeberg recipes use "owner/repo"; we prefix with codeberg host.
              if (p.recipe.host or "") == "github" && p ? recipe.repo then
                "https://github.com/${p.recipe.repo}"
              else if (p.recipe.host or "") == "codeberg" && p ? recipe.repo then
                "https://codeberg.org/${p.recipe.repo}"
              else if (p.recipe.host or "") == "sourcehut" && p ? recipe.repo then
                "https://git.sr.ht/~${p.recipe.repo}"
              else if (p.recipe.type or "git") == "git" && p ? recipe.repo && (p.recipe.host or null) == null then
                p.recipe.repo
              else
                extraUrls.${name} or epkg.src.gitRepoUrl or (
                  if isElpa then
                    "https://github.com/emacs-straight/${name}"
                  else if codeberg != null then
                    (lib.head codeberg) + ".git"
                  else
                    (
                      let
                        recipe = lib.generators.toPretty { } (p.recipe or "missing");
                      in
                      throw "${name}: cannot derive url from recipe ${recipe}"
                    )
                );
            # Use the fetchTree / fetchGit primops instead of nixpkgs's
            # fetchFromGitHub because they allow fetching a specific git commit
            # without a hash.
            fetchGitArgs = {
              inherit url;
              rev = pin;
              allRefs = true;
              # Skip submodules by default because they seem to be hitting
              # https://github.com/NixOS/nix/issues/10773 (or a similar caching issue).
              # (Packages that do need submodules never use the forge tarball
              # fetchers: see the dispatch below.)
              submodules = !(p.recipe.nonrecursive or true);
              # TODO: pull ref from derivation.src when not pulling it from p.recipe?
              # Note Doom does have packages with pin + branch (or nonrecursive) set,
              # expecting to inherit the rest of the recipe from Straight.

              # Always specify a ref to work around https://github.com/NixOS/nix/issues/10773
              ref = p.recipe.branch or "HEAD";

              # Keep this false: shallow fetches of specific revs do not work with
              # all git servers (https://github.com/NixOS/nix/issues/11012), and
              # since Nix 2.23 fetchTree's git fetcher is shallow by default and
              # ignores ref/allRefs while shallow.
              shallow = false;
            };
            # Prefer a hash from the fetchHashes lock file: with a known hash we
            # can use nixpkgs's fetchgit (a fixed-output derivation fetched at
            # build time, substitutable from binary caches) instead of an
            # eval-time fetcher. An entry is only used if its url and rev still
            # match, so a stale lock file cannot fetch the wrong source.
            lockEntry = fetchLock.${name} or null;
            lockValid =
              lockEntry != null
              && lockEntry.rev or null == pin
              && lockEntry.url or null == url
              # Lock entries without the field were hashed without submodules.
              && lockEntry.submodules or false == fetchGitArgs.submodules;
            missingLockMsg = "nix-doom-emacs-unstraightened: ${name}: no valid entry in fetchHashes file (rerun generateFetchHashes to update it)";
            srcLocked = fetchgit {
              inherit url;
              rev = pin;
              hash = lockEntry.hash;
              fetchSubmodules = fetchGitArgs.submodules;
            };
            src =
              if fetchHashes != null && lockValid then
                srcLocked
              else if fetchHashes != null && strictFetchHashes then
                throw missingLockMsg
              else
                lib.warnIf (
                  fetchHashes != null
                ) "${missingLockMsg}; falling back to an eval-time fetch" srcEvalTime;
            # Like src, but never a strict-mode throw: dependency scanning is
            # forced when evaluating generateFetchHashes, which must remain
            # evaluable with a stale lock file in order to regenerate it.
            scanSrc = if fetchHashes != null && lockValid then srcLocked else srcEvalTime;
            srcEvalTime =
              if useFetchTree then
                # Keep "builtins" for flake-compat compat.
                # (Also: accessing fetchTree through builtins avoids an eval-time
                # error on evaluators that lack it but take the fetchGit branch.)
                builtins.fetchTree (
                  # Forge-generated tarballs do not include submodules, so only
                  # take the tarball fast paths when submodules are not needed.
                  if fetchGitArgs.submodules then
                    (
                      {
                        type = "git";
                      }
                      // fetchGitArgs
                    )
                  else if lib.hasPrefix "https://github.com/" url then
                    let
                      tail = lib.removePrefix "https://github.com/" url;
                      split = lib.splitString "/" tail;
                      owner = lib.head split;
                      repo = lib.removeSuffix ".git" (lib.elemAt split 1);
                    in
                    {
                      type = "github";
                      inherit owner repo;
                      rev = pin;
                    }
                  else if lib.hasPrefix "https://git.sr.ht/" url then
                    let
                      tail = lib.removePrefix "https://git.sr.ht/" url;
                      split = lib.splitString "/" tail;
                      owner = lib.head split;
                      # Mirror GitHub handling and strip optional ".git" suffix.
                      repo = lib.removeSuffix ".git" (lib.elemAt split 1);
                    in
                    {
                      type = "sourcehut";
                      inherit owner repo;
                      rev = pin;
                    }
                  else
                    (
                      {
                        type = "git";
                      }
                      // fetchGitArgs
                    )
                )
              else
                # Legacy code path for evaluators without fetchTree.
                fetchGit fetchGitArgs;
            # Run locally to avoid a network roundtrip.
            reqfile = runCommandLocal "${name}-deps" {
              src = scanSrc;
              inherit name;
              emacs = lib.getExe emacs;
              printDeps = ./build-helpers/print-deps.el;
            } "$emacs -Q --batch --script $printDeps $src $name > $out";
            # json-encode encodes the empty list as null (nil), not [].
            reqlist = lib.defaultTo [ ] (lib.importJSON reqfile);
          in
          if pin != null then
            epkg.overrideAttrs (old: {
              inherit src;
              version = snapshotVersion;
              commit = pin;
              passthru = (old.passthru or { }) // {
                # elisp-packages-late checks for this.
                doom-emacs-pinned = true;
                # Consumed by the fetchHashes lock generator (see fetchInfo below).
                # `name` is the fetchLock lookup key used above: record it here
                # rather than deriving a key from pname/ename later, which can
                # differ (or be absent) for aliased packages.
                unstraightenedFetchInfo = {
                  inherit name url;
                  rev = pin;
                  submodules = fetchGitArgs.submodules;
                };
              };
            })
          else
            epkg;
        # Hack: we call makePackage for everything (not just doomPackageSet), just to hit the
        # repoToPin check. We cannot easily call it just for transitive dependencies, because we
        # need makePackage to figure out what the dependencies (for packages not in esuper) are.
        # But we do need some filtering (currently just "emacs" itself) to avoid infinite recursion
        # while populating repoToPin.
        upstreamWithPins = lib.mapAttrs (
          n: p: if (!lib.isDerivation p) || p == esuper.emacs then p else makePackage n { }
        ) esuper;
        doomPackages = lib.mapAttrs makePackage doomPackageSet;
        allPackages = upstreamWithPins // doomPackages;
      in
      allPackages
    )
    (eself: esuper: callPackages ./elisp-packages-late.nix { inherit esuper eself; })
    (
      eself: esuper:
      let
        manglePackage =
          name: pkg:
          let
            isLspModeOrDependant =
              # This causes infinite recursion, and I have not wrapped my head around why yet:
              # (name == "lsp-mode") || lib.elem esuper.lsp-mode pkg.packageRequires;
              # So check by package name.
              (name == "lsp-mode")
              || (lib.elem "lsp-mode" (map (p: p.ename or "not-a-package") (pkg.packageRequires or [ ])));
          in
          pkg.overrideAttrs (
            lib.optionalAttrs isLspModeOrDependant {
              # TODO: simplify if https://github.com/NixOS/nixpkgs/pull/452898 is merged.
              preBuild =
                let
                  origPreBuild = pkg.preBuild or "";
                  origPreBuildString = if origPreBuild == null then "" else origPreBuild;
                in
                origPreBuildString
                + ''
                  export LSP_USE_PLISTS=1
                '';
            }
          );
        # TODO: very similar map to the upstreamWithPins one. Rework makePackage signature for reuse?
        result = lib.mapAttrs (
          name: pkg: if (!lib.isDerivation pkg) || pkg == esuper.emacs then pkg else (manglePackage name pkg)
        ) esuper;
      in
      result
    )
    emacsPackageOverrides
  ];

  # Step 3: Build an emacsWithPackages, pulling all packages from step 1 from
  # the set from step 2.
  packageList = epkgs: (lib.attrVals (lib.attrNames doomPackageSet) epkgs) ++ (extraPackages epkgs);
  emacsWithPackages = doomEmacsPackages.emacsWithPackages packageList;

  # Every pinned package reachable from the requested package set, mapped to
  # the information needed to prefetch it. This is the input for
  # generateFetchHashes (and uses the same eval-time fetches as a normal
  # build, so generating a lock file does not require one).
  fetchInfo =
    let
      # Key pinned packages by their lock name so aliased packages built from
      # the same derivation (e.g. opencl-mode = opencl-c-mode) each keep their
      # own entry; everything else dedups by derivation name.
      mkItem = p: {
        key =
          if p ? unstraightenedFetchInfo then "locked:${p.unstraightenedFetchInfo.name}" else "drv:${p.name}";
        inherit p;
      };
      closure = builtins.genericClosure {
        startSet = map mkItem (lib.filter lib.isDerivation (packageList doomEmacsPackages));
        operator = { p, ... }: map mkItem (lib.filter lib.isDerivation (p.packageRequires or [ ]));
      };
    in
    lib.listToAttrs (
      lib.concatMap (
        { p, ... }:
        lib.optional (p ? unstraightenedFetchInfo) (
          lib.nameValuePair p.unstraightenedFetchInfo.name (removeAttrs p.unstraightenedFetchInfo [ "name" ])
        )
      ) closure
    );

  fetchInfoFile = writeText "unstraightened-fetch-info.json" (builtins.toJSON fetchInfo);

  # Writes (or refreshes) the JSON file consumed by the fetchHashes argument.
  # Entries whose url and rev are unchanged keep their hash; everything else
  # is prefetched with nix-prefetch-git, which computes the same hash
  # nixpkgs's fetchgit expects.
  generateFetchHashes = writeShellApplication {
    name = "generate-fetch-hashes";
    runtimeInputs = [
      jq
      nix-prefetch-git
    ];
    text = ''
      lockfile="''${1:?usage: generate-fetch-hashes LOCKFILE (updated in place, created if missing)}"
      info=${fetchInfoFile}
      existing="{}"
      if [[ -e "$lockfile" ]]; then
        existing=$(cat "$lockfile")
      fi
      tmpdir=$(mktemp -d)
      trap 'rm -rf "$tmpdir"' EXIT
      export existing tmpdir

      prefetch_one() {
        local name url rev submodules hash
        IFS=$'\t' read -r name url rev submodules <<< "$1"
        # Keep the existing hash if this pin did not change.
        if jq -e --arg n "$name" --arg u "$url" --arg r "$rev" --argjson s "$submodules" \
          '.[$n] | select(.url == $u and .rev == $r and ((.submodules // false) == $s) and ((.hash // "") != ""))' \
          <<< "$existing" > /dev/null; then
          jq --arg n "$name" --argjson s "$submodules" '{($n): (.[$n] + { submodules: $s })}' \
            <<< "$existing" > "$tmpdir/$name.json"
          return
        fi
        echo "prefetching $name ($url @ $rev)" >&2
        local args=(--url "$url" --rev "$rev" --quiet)
        if [[ "$submodules" == "true" ]]; then
          args+=(--fetch-submodules)
        fi
        hash=$(nix-prefetch-git "''${args[@]}" | jq -re '.hash')
        if [[ "$hash" != sha256-* ]]; then
          echo "unexpected hash for $name: $hash" >&2
          return 1
        fi
        jq -n --arg n "$name" --arg u "$url" --arg r "$rev" --argjson s "$submodules" --arg h "$hash" \
          '{($n): {url: $u, rev: $r, submodules: $s, hash: $h}}' > "$tmpdir/$name.json"
      }
      export -f prefetch_one

      # The single quotes around the inner bash -c command are intentional;
      # set -e in the child makes xargs propagate prefetch failures (exit 123).
      # shellcheck disable=SC2016
      jq -r 'to_entries[]
        | [.key, .value.url, .value.rev, (.value.submodules // false | tostring)]
        | @tsv' "$info" \
        | xargs -d '\n' -P "''${UNSTRAIGHTENED_PREFETCH_JOBS:-8}" -I{} \
          bash -c 'set -euo pipefail; prefetch_one "$1"' _ {}

      jq -s -S 'add // {}' "$tmpdir"/*.json > "$lockfile.tmp"
      mv "$lockfile.tmp" "$lockfile"
      echo "wrote $lockfile ($(jq 'length' "$lockfile") entries)" >&2
    '';
  };

  # Step 4: build a DOOMDIR, Doom profile and profile loader using Emacs from
  # step 3 and packages.el from step 1.
  #
  # Do this all in one derivation because these refer back to each other:
  # - init.el in DOOMDIR refers to the straight.el build cache generated along
  #   with the profile
  # - The path to the generated profile is included in the loader
  # - Generating the profile depends on the loader

  doomProfile = stdenvNoCC.mkDerivation {
    name = "doom-profile";
    buildCommandPath = ./build-helpers/build-doom-profile.sh;

    inherit
      doomIntermediates
      doomModules
      doomSource
      runtimeShell
      ;
    doomDir = doomDir';
    profileName = nonEmptyProfileName;
    noProfileHack = profileName == "";
    buildProfileLoader = ./build-helpers/build-profile-loader;
    buildProfile = ./build-helpers/build-profile;
    initEl = ./init.el;
    EMACS = lib.getExe emacsWithPackages;
    # Enable this to troubleshoot failures at this step.
    #DEBUG = "1";

    # Required to avoid Doom erroring out at startup.
    nativeBuildInputs = [ git ];
    # Force local build in case the user init.el does something weird.
    preferLocalBuild = true;
    allowSubstitutes = false;
  };

  # Step 5: write wrappers to start the whole thing.

  # makeBinaryWrapper pulls in a compiler, so don't force this one local.
  doomEmacs = stdenv.mkDerivation {
    name = "doom-emacs";
    buildCommandPath = ./build-helpers/build-doom-emacs.sh;

    extraBinPackagesPath = lib.makeBinPath extraBinPackages;

    # emacsWithPackages also accessed externally (for pushing to Cachix).
    inherit
      doomProfile
      doomLocalDir
      doomSource
      emacsWithPackages
      lspUsePlists
      ;
    profileName = nonEmptyProfileName;

    nativeBuildInputs = [ makeBinaryWrapper ];

    passthru = {
      inherit fetchInfo fetchInfoFile generateFetchHashes;
    };
  };

  emacsWithDoom = stdenvNoCC.mkDerivation {
    inherit (lib.appendToName "with-doom" emacs) name;
    inherit (emacs) meta;
    inherit doomEmacs emacs;
    buildCommandPath = ./build-helpers/build-emacs-with-doom.sh;

    # Force local build as it's near-trivial.
    preferLocalBuild = true;
    allowSubstitutes = false;

    passthru = {
      inherit fetchInfo fetchInfoFile generateFetchHashes;
    };
  };
in
{
  inherit doomEmacs emacsWithDoom;
}
