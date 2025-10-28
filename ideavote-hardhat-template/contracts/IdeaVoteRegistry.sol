// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FHE, euint32, externalEuint32} from "@fhevm/solidity/lib/FHE.sol";
import {SepoliaConfig} from "@fhevm/solidity/config/ZamaConfig.sol";

/// @title IdeaVoteRegistry — 链上创意投票榜（FHE 支持）
/// @notice MVP：提交创意（IPFS metadataURI）、单票投票（每地址对同一 idea 一票）、周期榜快照
contract IdeaVoteRegistry is SepoliaConfig {
    struct Idea {
        address author;
        string metadataURI; // IPFS JSON
        uint64 submitTime;
        uint64 startTime; // 投票开始时间（秒）
        uint64 endTime;   // 投票结束时间（秒）
        string[] options; // 选项（小数组，MVP）
        euint32[] encVotesByChoice;   // 每个选项的加密计数
        uint32[] publicVotesByChoice; // 每个选项的公开计数（用于排序/快照/图表）
    }

    event IdeaSubmitted(address indexed author, uint256 indexed ideaId, string metadataURI);
    event Voted(address indexed voter, uint256 indexed ideaId, uint8 choice, uint256 weight);
    event EpochClosed(uint64 indexed epochId, uint256[] topIdeaIds);

    uint256 public nextIdeaId;
    mapping(uint256 => Idea) private _ideas;
    mapping(uint256 => mapping(address => bool)) public hasVoted; // 每地址单票

    // Epoch 配置与快照
    uint64 public currentEpochId;
    uint64 public epochDuration; // 秒
    uint64 public epochStart;
    uint8 public topN; // 每期快照最多 N 条
    mapping(uint64 => uint256[]) private _epochTop; // 快照（存储 topN 的 ideaId 列表）

    constructor(uint64 initialEpochDuration, uint8 initialTopN) {
        require(initialEpochDuration >= 60, "epoch too short");
        require(initialTopN > 0 && initialTopN <= 50, "invalid topN");
        epochDuration = initialEpochDuration;
        epochStart = uint64(block.timestamp);
        currentEpochId = 1;
        topN = initialTopN;
    }

    /// @notice 提交创意，metadataURI 指向 IPFS JSON
    function submitIdea(
        string calldata metadataURI,
        string[] calldata choices,
        uint64 startTs,
        uint64 endTs
    ) external returns (uint256 ideaId) {
        require(bytes(metadataURI).length > 0 && bytes(metadataURI).length <= 256, "bad uri");
        require(choices.length >= 2 && choices.length <= 10, "bad choices");
        require(endTs > startTs, "bad time range");
        require(startTs >= block.timestamp, "start in past");
        uint64 dur = endTs - startTs;
        require(dur >= 60 && dur <= 90 days, "bad duration");

        ideaId = nextIdeaId++;
        Idea storage I = _ideas[ideaId];
        I.author = msg.sender;
        I.metadataURI = metadataURI;
        I.submitTime = uint64(block.timestamp);
        I.startTime = startTs;
        I.endTime = endTs;

        // 初始化选项与计数
        for (uint256 i = 0; i < choices.length; i++) {
            I.options.push(choices[i]);
            I.encVotesByChoice.push(FHE.asEuint32(0));
            I.publicVotesByChoice.push(0);
            FHE.allowThis(I.encVotesByChoice[i]);
        }

        emit IdeaSubmitted(msg.sender, ideaId, metadataURI);
    }

    /// @notice 对指定 idea 投票（FHE 输入为 1，前端加密并附带 proof）。
    /// @dev 合约同时维护公开票数，便于实时排行；FHE 计数用于隐私与后续扩展。
    function vote(uint256 ideaId, uint8 choice, externalEuint32 input, bytes calldata proof) external {
        _rollEpochIfNeeded();
        require(ideaId < nextIdeaId, "idea not found");
        require(!hasVoted[ideaId][msg.sender], "already voted");
        require(block.timestamp >= _ideas[ideaId].startTime, "voting not started");
        require(block.timestamp <= _ideas[ideaId].endTime, "voting closed");
        require(choice < _ideas[ideaId].options.length, "bad choice");

        Idea storage I = _ideas[ideaId];
        // FHE: 外部密文 → 内部密文；裁剪为 1，累加到对应选项
        euint32 v = FHE.fromExternal(input, proof);
        euint32 one = FHE.asEuint32(1);
        euint32 clamped = FHE.min(v, one);
        I.encVotesByChoice[choice] = FHE.add(I.encVotesByChoice[choice], clamped);

        // 公开计数（用于图表/排序）
        unchecked { I.publicVotesByChoice[choice] += 1; }

        hasVoted[ideaId][msg.sender] = true;

        // 累加后保持合约可访问，并授权当前投票者可解密
        FHE.allowThis(I.encVotesByChoice[choice]);
        FHE.allow(I.encVotesByChoice[choice], msg.sender);
        // 允许当前用户查看所有选项的累计票数（便于前端在一次解密中展示完整结果）
        for (uint256 i = 0; i < I.encVotesByChoice.length; i++) {
            if (i != choice) {
                FHE.allowThis(I.encVotesByChoice[i]);
                FHE.allow(I.encVotesByChoice[i], msg.sender);
            }
        }
        emit Voted(msg.sender, ideaId, choice, 1);
    }

    /// @notice 作者授权某地址可解密该 idea 的加密票数
    function grantDecrypt(uint256 ideaId, address user) external {
        require(ideaId < nextIdeaId, "idea not found");
        require(user != address(0), "zero addr");
        Idea storage I = _ideas[ideaId];
        require(msg.sender == I.author, "not author");
        for (uint256 i = 0; i < I.encVotesByChoice.length; i++) {
            FHE.allow(I.encVotesByChoice[i], user);
            FHE.allowThis(I.encVotesByChoice[i]);
        }
    }

    /// @notice 返回某个选项的加密票数句柄（前端 userDecrypt）
    function getEncryptedVotes(uint256 ideaId, uint8 choice) external view returns (euint32) {
        require(ideaId < nextIdeaId, "idea not found");
        require(choice < _ideas[ideaId].options.length, "bad choice");
        return _ideas[ideaId].encVotesByChoice[choice];
    }

    /// @notice 读取 idea 信息（返回公开票数数组用于 UI）
    function getIdea(uint256 ideaId)
        external
        view
        returns (
            address author,
            string memory metadataURI,
            uint64 submitTime,
            uint64 startTime,
            uint64 endTime,
            string[] memory options,
            uint32[] memory publicVotesByChoice
        )
    {
        require(ideaId < nextIdeaId, "idea not found");
        Idea storage I = _ideas[ideaId];
        return (
            I.author,
            I.metadataURI,
            I.submitTime,
            I.startTime,
            I.endTime,
            I.options,
            I.publicVotesByChoice
        );
    }

    /// @notice 结束当前 Epoch：由任何人调用，提交候选集合用于生成快照（避免链上全量排序的高 gas）。
    /// @param candidates 候选 ideaId 列表（前端/脚本按 publicVotes 预筛 topK 后提交）
    function endEpoch(uint256[] calldata candidates) external {
        require(_isEpochOver(), "epoch ongoing");
        uint64 epochId = currentEpochId;

        // 选择前 topN（按 publicVotes 排序，等值按较小 id 先）
        uint256 len = candidates.length;
        require(len > 0 && len <= 1000, "bad candidates");

        // 简单选择排序（N 很小时更省 gas；限制 candidates 长度）
        uint256 n = topN;
        uint256[] memory buffer = new uint256[](len);
        for (uint256 i = 0; i < len; i++) buffer[i] = candidates[i];

        for (uint256 i = 0; i < len; i++) {
            require(buffer[i] < nextIdeaId, "candidate not found");
        }

        for (uint256 i = 0; i < len; i++) {
            uint256 best = i;
            for (uint256 j = i + 1; j < len; j++) {
                if (_better(buffer[j], buffer[best])) best = j;
            }
            if (best != i) {
                (buffer[i], buffer[best]) = (buffer[best], buffer[i]);
            }
        }

        uint256 outLen = len < n ? len : n;
        uint256[] memory top = new uint256[](outLen);
        for (uint256 i = 0; i < outLen; i++) top[i] = buffer[i];

        _epochTop[epochId] = top;
        emit EpochClosed(epochId, top);

        // 开启新 epoch
        currentEpochId = epochId + 1;
        epochStart = uint64(block.timestamp);
    }

    // removed old getIdea (encVotes/publicVotes) after multi-choice refactor

    /// @notice 读取某期榜单前 N（快照）
    function getTopIdeas(uint64 epochId) external view returns (uint256[] memory) {
        return _epochTop[epochId];
    }

    /// @notice 获取当前 epoch 剩余时间（秒）
    function timeToEpochEnd() external view returns (uint64) {
        uint64 nowTs = uint64(block.timestamp);
        if (nowTs >= epochStart + epochDuration) return 0;
        return epochStart + epochDuration - nowTs;
    }

    /// @notice 管理：调整 epoch 时长与 topN（仅示意，MVP 暂不加权限控制，后续可引入 Ownable）
    function setEpochConfig(uint64 newDuration, uint8 newTopN) external {
        require(newDuration >= 60, "epoch too short");
        require(newTopN > 0 && newTopN <= 50, "invalid topN");
        epochDuration = newDuration;
        topN = newTopN;
    }

    function _better(uint256 a, uint256 b) internal view returns (bool) {
        uint32 va = 0;
        uint32 vb = 0;
        uint32[] storage A = _ideas[a].publicVotesByChoice;
        uint32[] storage B = _ideas[b].publicVotesByChoice;
        for (uint256 i = 0; i < A.length; i++) va += A[i];
        for (uint256 j = 0; j < B.length; j++) vb += B[j];
        if (va == vb) return a < b;
        return va > vb;
    }

    function _isEpochOver() internal view returns (bool) {
        return block.timestamp >= epochStart + epochDuration;
    }

    function _rollEpochIfNeeded() internal {
        if (_isEpochOver()) {
            // 不自动排序快照；由 endEpoch 外部触发生成快照
            currentEpochId += 1;
            epochStart = uint64(block.timestamp);
        }
    }
}


