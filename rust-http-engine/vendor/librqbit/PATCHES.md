# Local changes to librqbit 9.1.0

Source: crates.io release from rqbit commit `4309d38769ef93f6ee4f01a1ab147009a197fa8f`.

- Allow a task to persist its piece bitfield independently of the session registry. ClearDownload owns task restoration and selects the storage layout for each task.
- Treat hash mismatches as invalid fast-resume records. Fall back to a full check if a record cannot be read, and use memory if it cannot be saved.
- Report coverage of missing selected pieces across connected peers. Retry peers through the existing backoff path when outstanding block requests receive no data for 60 seconds.
