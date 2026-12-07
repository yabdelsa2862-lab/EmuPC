# Amazon Games (Prime Gaming)

EmuPC lists, installs and starts the games of an Amazon Games account, the way
[Nile](https://github.com/imLinguin/nile) (GPL-3.0, used by Heroic on Linux) does.
There is no Amazon launcher in the prefix. `env.MADEIRA_AMAZON = 0` turns it off.

Code: `app/Madeira/SwiftAmazon/AmazonAPI.swift` (services, manifest),
`SwiftAmazon/AmazonDownloader.swift` (files), `AmazonLibrary.swift` (account,
queue, launch), `AmazonGames.swift` (library section, sheets, settings, sign-in).

## Sign-in

Amazon's web login for a registered device, in a private `WKWebView`:

1. A new device serial (32 hex digits), a PKCE verifier and its S256 challenge.
   The client id is the hex of `<serial>#A2UMVHOX7UP4V7` (the Amazon Games app's
   device type).
2. `https://www.amazon.com/ap/signin?...` with `openid.assoc_handle =
   amzn_sonic_games_launcher`, `openid.oa2.scope = device_auth_access` and
   `openid.return_to = https://www.amazon.com`.
3. The login redirects to `https://www.amazon.com/?...openid.oa2.authorization_code=...`;
   the web view stops that navigation and takes the code.
4. `POST https://api.amazon.com/auth/register` with the code and verifier
   registers the device and returns bearer tokens, the customer's name and id and
   the registered serial.

Tokens live in one Keychain item (`madeira.amazon.tokens`). The access token is
refreshed with `POST /auth/token`; signing out calls `/auth/deregister`.

## Library

`POST https://gaming.amazon.com/api/distribution/entitlements`,
`X-Amz-Target: com.amazon.animusdistributionservice.entitlement.AnimusEntitlementsService.GetEntitlements`,
`x-amzn-token: <access token>`, in pages of 50 (`nextToken`). The hardware hash is
the upper-case SHA-256 of the device serial. Cover: `productDetail.details.backgroundUrl2`,
else `productDetail.iconUrl`. Update checks: `GetLiveVersionIds`.

## Downloads

`GetGameDownload` (entitlement id) returns `downloadUrl`, `versionId` and
sometimes `downloadCookieHeaders` (CloudFront cookies, sent as `Cookie` with every
request below). The download URL carries a signed query, which stays when a path
is added.

- `<downloadUrl path>/manifest.proto`: a 4-byte big-endian header length, the
  `ManifestHeader` message (compression, signature), then the `Manifest`
  message, xz-compressed (liblzma's auto decoder, `lzma_shim_auto_decode`) and
  signed with Amazon's RSA key (PKCS #1 v1.5, SHA-256; checked before use).
  proto2 leaves default values (0) out: no signature algorithm field means
  `sha256_with_rsa`. Only the first package is installed, as Nile does.
- `<downloadUrl path>/files/<sha256 hex>`: each file whole. Six at a time, to a
  `.emupc-part` file, size and SHA-256 checked, then moved in.

Install folder: `C:\Amazon Games\Library\<title>`. Finished files are journaled
per build (Application Support/Madeira/amazon-downloads), so a pause continues.
An update keeps files whose path and hash match the installed build; a repair
hashes every file. Files the new build dropped are deleted.

Tested against the Amazon Games app's own public channel: its manifest (1,625
files) parses and verifies, and a file fetched by hash matches.

## Starting a game

`fuel.json` at the top of the build (JSON5): `Main.Command` is the program,
`Main.Args` its arguments and `Main.WorkingSubdirOverride` its working folder
(else the install folder, as Nile). They become the library entry's program,
arguments and working folder, and follow later builds unless changed by hand.

Before each start, the Amazon Games app's environment is set (and removed before
any other game): `FUEL_DIR`, `AMAZON_GAMES_SDK_PATH`,
`AMAZON_GAMES_FUEL_ENTITLEMENT_ID`, `AMAZON_GAMES_FUEL_PRODUCT_SKU`,
`AMAZON_GAMES_FUEL_DISPLAY_NAME`. The SDK they point to (`FuelSDK_x64.dll`,
`AmazonGamesSDK_*`) is taken once from the Amazon Games app's own build, on the
device, into `C:\madeira-amazon\SDK`; it is never part of the IPA. A game that
never loads it starts even when it could not be fetched.

## Not done

- SHAKE128 file hashes are not checked (CryptoKit has no SHAKE; Amazon's builds
  use SHA-256).
- Amazon's delta patches (`GetPatches`, FUEL_PATCH): updates fetch changed files whole.
- Not tested with a signed-in account yet.

Log tags: `[amazon-api]`, `[amazon-library]`, `[amazon-download]`, `[amazon-launch]`.
