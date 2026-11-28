// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {IRegistry} from "../registry/IRegistry.sol";
import {Profiles} from "../Types.sol";

/// A profile as a registry lists it: an entry of the `PROFILE` category on the zero line, whose id is
/// its data's (`Profiles.entryId`).
library ProfileEntries {
    /// The registry's category of a profile entry.
    uint8 internal constant CATEGORY = 3;

    /// The profile entry is not one, not listed, or (asked open) retired.
    error BadProfile();

    /// The data of registry `r`'s `PROFILE` entry `id` on the zero line, listed and, when `open`, not
    /// retired. Else `BadProfile`.
    function read(IRegistry r, bytes32 id, bool open) internal view returns (bytes memory data) {
        IRegistry.Entry memory e = r.entry(id);
        data = e.data;
        if (
            e.category != CATEGORY || e.line != bytes32(0) || e.listedAt == 0 || (open && e.retiredAt != 0)
                || Profiles.entryId(data) != id
        ) revert BadProfile();
    }
}
