// SPDX-License-Identifier: LicenseRef-DLTX-Source-1.0
pragma solidity 0.8.38;

import {ControlStore, MemberStore, TransferStore} from "../src/MemberState.sol";
import {HubFeeStore, HubReportStore, HubKindStore, HubUnwindStore} from "../src/HubState.sol";
import {AaveStore} from "../src/AaveV3LegState.sol";
import {HyperliquidStore} from "../src/HyperliquidLegState.sol";
import {KernelStore} from "../src/kernel/KernelStore.sol";
import {OwnerStore} from "../src/OwnerStore.sol";

/// Never deployed: one variable per storage namespace of the contracts' first release (the kernel's
/// and every member's), so `forge inspect LayoutProbe storageLayout` expands each namespace's fields for
/// the pinned layout.
contract LayoutProbe {
    KernelStore.Layout kernel;
    MemberStore.MemberLayout member;
    ControlStore.ControlLayout control;
    TransferStore.TransferLayout money;
    HubFeeStore.HubFeeLayout hubFee;
    HubReportStore.HubReportLayout hubReports;
    HubUnwindStore.HubUnwindLayout hubUnwind;
    HubKindStore.HubKindLayout hubKind;
    AaveStore.AaveLayout aave;
    HyperliquidStore.HyperliquidLayout hyperCore;
    OwnerStore.OwnerLayout owner;
}
