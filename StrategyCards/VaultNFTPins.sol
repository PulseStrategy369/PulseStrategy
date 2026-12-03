// SPDX-License-Identifier: MIT
pragma solidity 0.8.29;


interface IPinNFT {
    function ownerOf(uint256 id) external view returns (address);
}

contract VaultNFTPins {
    error NotTokenOwner();

    struct Pin {
        address set;
        uint256 id;
    }

    mapping(address => Pin) public pinOf;

    event Pinned(address indexed wallet, address indexed set, uint256 id);
    event Unpinned(address indexed wallet);

    function pin(address set, uint256 id) external {
        if (set == address(0) || IPinNFT(set).ownerOf(id) != msg.sender) revert NotTokenOwner();
        pinOf[msg.sender] = Pin(set, id);
        emit Pinned(msg.sender, set, id);
    }

    function unpin() external {
        delete pinOf[msg.sender];
        emit Unpinned(msg.sender);
    }

    /// `ok` is true only while `wallet` still owns that token. After a sale or
    /// burn, the stored pin stays until they pin something else or unpin, but
    /// PulseVerify must treat `ok == false` as the placeholder.
    function activePin(address wallet) external view returns (address set, uint256 id, bool ok) {
        Pin memory p = pinOf[wallet];
        set = p.set;
        id = p.id;
        if (p.set == address(0)) return (address(0), 0, false);
        try IPinNFT(p.set).ownerOf(p.id) returns (address o) {
            ok = o == wallet;
        } catch {
            ok = false;
        }
    }
}
