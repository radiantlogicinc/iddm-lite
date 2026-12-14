# Upgrading IDDM Lite to Newer IDDM Version

Upgrading IDDM Lite to a newer IDDM version is supported. You update the version in `.env` with a script, then stop,
rebuild and start the application. An upgrade from v8 to v9 converts your application data and needs extra care,
described in [Upgrading from v8 to v9](#upgrading-from-v8-to-v9).

## The Version Variables

The `.env` file at the root of this project controls which images IDDM Lite runs:

- `IDDM_VERSION` is the IDDM version that IDDM Lite tracks, such as `8.5.2`. This is the version you change when you
  upgrade.
- `ZOOKEEPER_BASE_VERSION` is the Zookeeper base version, the version of Zookeeper itself, such as `3.5.8`. It is
  separate from the IDDM version and changes very infrequently, so it usually stays the same across an upgrade.
- `ZOOKEEPER_VERSION` is derived automatically from the two variables above, because the Zookeeper images are tagged
  with both. Never edit it by hand.

Rather than working out the right values yourself, use the `update_iddm_env.sh` script described below. It looks up the
correct `ZOOKEEPER_BASE_VERSION` for the IDDM version you want and writes both variables to `.env` together, so they
can never fall out of step.

**Note:** The script requires the `jq` and `curl` commands to be installed on the server.

## Update the Version

From the root of this project, run:

```bash
./update_iddm_env.sh
```

The script asks which IDDM version to upgrade to, and offers the current version as the default. Enter the IDDM version
you want and press enter.

The script then checks which Zookeeper image has been published for that IDDM version and updates `.env` accordingly.
If it reports a problem instead, it has changed nothing. Read the message and follow what it tells you to do.

## Stop, Rebuild, and Start

To perform the upgrade, first stop the running IDDM Lite application with `./run.sh stop`. Then rebuild the images with
`./run.sh build-iddm`. Lastly, start IDDM Lite again with `./run.sh start`.

IDDM Lite automatically performs an upgrade operation on the application during startup, so startup may take a little
longer than normal. Once it completes, IDDM Lite is running on the newer version. When you upgrade from v8 to v9, read
[Upgrading from v8 to v9](#upgrading-from-v8-to-v9) first.

## Upgrading from v8 to v9

IDDM Lite upgrades a v8 install to v9 on the first start of the v9 version. It exports the HDAP data with the v8 tools,
lets the v9 updater import it, and checks that every store was converted and loaded.

**Supported sources:** IDDM 8.5.0 up to, but not including, 9.0.0. If you run an older v8 version, upgrade to 8.5.0 or
later first.

**Back up first.** Stop IDDM Lite with `./run.sh stop`, then copy `${IDDM_DATA_ROOT}/fid` and
`${IDDM_DATA_ROOT}/zookeeper` by hand, using `sudo`. The upgrade changes your application data in place.

**The first start takes longer.** The export and import run before IDDM starts, so the first start of v9 takes
noticeably longer than a normal start. Do not stop the container during the first v9 start. If you think the upgrade has
failed, follow [If the upgrade fails](#if-the-upgrade-fails).

**Some error messages are normal.** During the upgrade, the FID container log shows the following error messages, each
followed by a stack trace. They are normal and do not mean the upgrade failed.

```text
ERROR org.apache.curator.framework.recipes.cache.NodeCache
java.lang.IllegalStateException: Expected state [STARTED] was [STOPPED]
ERROR org.apache.curator.framework.recipes.cache.PathChildrenCache
java.lang.IllegalStateException: Expected state [STARTED] was [STOPPED]
```

### If the upgrade fails

A failed upgrade shows as the `fid` container exiting. The cause is in `docker logs fid`.

If FID never finishes its start and `docker logs fid` shows `Failed to add store`, a store failed to open. The fix is to
restore the backup.

A restart does not recover a failed upgrade. Each later start fails the same way, so do not retry. There is no
automatic way back to v8.

Do not stop the container during the first v9 start. A stop in that window does not shut FID down cleanly, and the
recovery is to restore the backup.

To recover:

1. Stop all containers with `./run.sh stop`.
2. Restore both `${IDDM_DATA_ROOT}/fid` and `${IDDM_DATA_ROOT}/zookeeper` from the backup. This puts your application
   data back as it was before the upgrade.
3. Set `.env` back to the v8 version.
4. Run `./run.sh build-iddm`.
5. Run `./run.sh start`.
6. Contact Radiant Logic support.
