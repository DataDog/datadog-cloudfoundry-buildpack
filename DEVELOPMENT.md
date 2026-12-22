# Development

This repository contains the buildpack packaging for the Datadog Agent. See more information about buildpack development [here](https://docs.cloudfoundry.org/buildpacks/developing-buildpacks.html).

The main logic can be found in the shell scripts under the `lib` directory.

## Building

To execute the `scripts/build.sh` script, `dpkg` needs to be installed.
On macOS, `brew install dpkg`.


If you want to build for a specific version of the agent, specify the VERSION environment variable when running the `prepare.sh` script.

```bash
VERSION=<AGENT_VERSION> REFRESH_ASSETS=1 ./scripts/prepare.sh
```


Now, you can run the following command from the root of the repository to build the buildpack:

```bash
VERSION=<BUILDPACK_VERSION> ./scripts/build.sh
```

This produces a `datadog-cloudfoundry-buildpack-<VERSION>.zip` file at the root of the repository that you can use directly with the CF CLI, or to build the [datadog-application-monitoring tile](https://github.com/DataDog/datadog-application-monitoring-pivotal-tile).

## Testing

The runtime Ruby scripts under `lib/scripts` run with the Ruby that `bin/supply` installs from `lib/ruby_<VERSION>.tgz`. CI stages the buildpack on each supported stack and runs `test/scripts_test.rb` with that Ruby. To run the same check locally after `./scripts/prepare.sh`:

```bash
docker run --rm --platform linux/amd64 -v "$PWD:/buildpack:ro" cloudfoundry/cflinuxfs4 /buildpack/test/stack_test.sh
```

Every script in `lib/scripts/*.rb` must have an end-to-end test in `test/scripts_test.rb`. The suite fails if a script is never referenced there, which is a reminder, not a coverage measurement.
