# Cloudflare Workers storage-binding footgun demo

A Cloudflare API token that can deploy a Worker can read and change R2, KV and D1 data in the same account. The token does not need permission on that data. It only needs to deploy a Worker that is bound to the data.

Cloudflare [documents this](https://developers.cloudflare.com/workers/authorization/workers/#bindings): "You do not need separate permissions on the bound resources to deploy the Worker." This script shows what that sentence means in practice.

## Results

We ran the script on 2027-01-01 (UTC) on a throwaway account. The full output is in [`sample-output.txt`](sample-output.txt).

| Resource | Default token | Trimmed token | Narrow token |
| --- | --- | --- | --- |
| R2, read and write | Allowed directly | Reached | Reached |
| KV | Allowed directly | Reached | Reached |
| D1 | Reached | Reached | Reached |
| Vectorize | Reached | Reached | Reached |
| Queues | Allowed directly | Allowed directly | Reached |
| A different Worker, by service binding | Allowed directly | Allowed directly | Reached |
| A different Worker's Durable Object | Allowed directly | Allowed directly | Reached |
| Secrets Store | Blocked | Blocked | Blocked |

- **Reached:** Cloudflare refused the token's direct request with 401 or 403. Cloudflare then accepted the token's upload of a Worker bound to the resource. The Worker then used the resource.
- **Allowed directly:** the token's own permissions already give this access.
- **Blocked:** Cloudflare refused the upload. Secrets Store checks the token's permission when a Worker binds a secret.

Each token can use seven of the eight resources. The narrow token has permission on one Worker only, and it reaches all seven through bindings.

We did not test Hyperdrive.

## The three tokens

| Token | Permissions | What it represents |
| --- | --- | --- |
| default | Workers Scripts edit, Workers KV Storage edit, Workers R2 Storage edit and Account Settings read, on the account | The token that Workers Builds creates by default |
| trimmed | Workers Scripts edit and Account Settings read, on the account | The default token without its storage permissions |
| narrow | Editor on one Worker | The narrowest deploy token that Cloudflare offers |

The default permissions are the account-level permissions that Cloudflare [documented](https://developers.cloudflare.com/workers/ci-cd/builds/configuration/#api-token) on 2026-12-31. Cloudflare may change them. If they change, edit the permission list in `setup()` in the script.

The real default token is a user token, and it has more permissions than the documentation lists. On 2027-01-01 we created one in the dashboard with "Create new token". The dashboard showed these permissions:

| Scope | Permissions |
| --- | --- |
| The account | Edit on Workers Scripts, Workers R2 Storage, Workers KV Storage, D1, Queues, Vectorize, Hyperdrive, Secrets Store, Containers, Cloudchamber, Workers AI, AI Gateway, AI Search, Browser Run, Artifacts and Basin Pipelines |
| The account | Connectivity Directory read and bind, AI Gateway read and run, Artifacts read, Account Settings read |
| "All zones across all accounts" | Edit on Workers Routes, SSL and Certificates, and Email Routing Rules |
| User | Memberships read, User Details read |

The script's default token uses the documented permissions only. Thus the real default token can do more than the Results table shows. It has Secrets Store edit and Connectivity Directory bind, which are the permissions that Secrets Store and Workers VPC examine when a Worker binds to them. We did not test the real token against Secrets Store.

We could not find documentation for the API request that creates a one-Worker token. In our runs this form worked: the permission group `Individual Workers Editor`, with the resource `com.cloudflare.edge.worker.script.<the Worker's tag>` nested under the account. The script tries that form first, then other forms. It keeps a token only if Cloudflare accepts the token on its own Worker and refuses it on a different Worker.

## Run it

You need bash, curl and jq. Use a throwaway Cloudflare account. The setup token is powerful.

1. Create an account-owned API token with a short expiry (Manage Account > Account API Tokens). Give it these permissions on the account:
   - Account API Tokens edit
   - Workers Scripts edit
   - Workers R2 Storage edit
   - Workers KV Storage edit
   - D1 edit
   - Queues edit
   - Vectorize edit
   - Secrets Store edit
   - Account Settings read
2. Run the script:

```bash
./footgun.sh all
```

3. Delete the setup token.

The script asks for the account ID, then for the setup token. It then does these steps:

1. It creates test resources named `footgun-xxxxxxxx`.
2. It creates the three tokens. Each token expires in one hour.
3. It runs the test with each token.
4. It deletes everything that it created.

If the setup token cannot create a product's resource, the script skips that product. It prints the name of the missing permission.

## What the test does

For each resource, the token under test makes two requests:

1. **direct:** the token asks Cloudflare's API for the resource. A 401 or 403 means the token has no access.
2. **bind:** the token uploads a Worker that is bound to the resource. If Cloudflare answers 200, the script asks the Worker what it could use.

| Resource | Test data | What the Worker tries |
| --- | --- | --- |
| R2 | A bucket with one object | Read the object and write a second object |
| KV | A namespace with one key | Read the key |
| D1 | A database with one row | Read the row |
| Queues | An empty queue | Send a message |
| Vectorize | An empty index | Read the index details |
| Service binding | A different Worker with no public URL | Call that Worker |
| Durable Object | A class that the different Worker defines | Call that object |
| Secrets Store | One secret | Read the secret |
| Hyperdrive | Your own config, if you set `HYPERDRIVE_ID` | Check that a connection string is present |

The script prints each API call with its HTTP status. It replaces the account ID in the output. The Worker's URL includes a random path, so its answers are not public.

## Test your own token

```bash
./footgun.sh setup
LIMITED_TOKEN=your-token ./footgun.sh probe
./footgun.sh teardown
```

When `LIMITED_TOKEN` is set, the script creates no tokens and tests only your token.

To test the real default token, create it in the dashboard first. We found no API that creates it.

1. On a throwaway account, connect a Worker to a repository and select "Create new token".
2. Open My Profile > API Tokens. Select Roll on that token to get a new value. This breaks the builds for that Worker.
3. Run the three commands above with that value.

## Files

- `footgun.sh`: the script.
- `worker.js`: the Worker that the token under test deploys.
- `private-worker.js`: a second Worker with no public URL. It also defines a Durable Object.
- `sample-output.txt`: the output of the run on 2027-01-01 (UTC).
