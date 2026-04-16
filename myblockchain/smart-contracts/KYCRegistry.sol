// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;
import "https://github.com/OpenZeppelin/openzeppelin-contracts/blob/v4.9.0/contracts/access/Ownable.sol";

/**
 * @title KYCRegistry
 * @dev Stores and manages KYC verification status and document hashes for users on the blockchain
 */
contract KYCRegistry is Ownable {
    mapping(address => bool) public isVerified;
    mapping(address => bytes32) private kycHash;

    event KYCVerified(address indexed user, bytes32 documentHash);

    constructor() {}

    function verifyUser(address user, bytes32 documentHash) external onlyOwner {
        require(user != address(0), "KYCRegistry: Invalid user address");
        isVerified[user] = true;
        kycHash[user] = documentHash;
        emit KYCVerified(user, documentHash);
    }

    function validateKYC(address user, bytes32 inputHash) external view returns (bool) {
        return isVerified[user] == true && kycHash[user] == inputHash;
    }
}
