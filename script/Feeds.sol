// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {MortiseDepositRouter} from "../src/MortiseDepositRouter.sol";

/// @notice Chainlink feeds of Robinhood Chain the deposit router values by: ETH, USDG and the Robinhood stock
/// tokens that have a feed. Feed addresses, descriptions and decimals were read on chain on 1 Dec 2026; stock
/// token addresses come from Robinhood's asset API and were checked by symbol on chain. The 24/7 feed is used
/// where a stock has one. Stock feeds that trade 24/5 accept answers up to 4 days old: on chain, the AAPL feed
/// went 57.7 hours without an update over the 27-30 Nov 2026 weekend, so a day would refuse stock deposits
/// every weekend; 4 days also covers a weekend with a market holiday. Feeds with a 24-hour heartbeat accept 26 hours:
/// USDG/USD updates every 86,400 to 86,430 seconds, so exactly a day would refuse deposits for seconds most days.
library Feeds {
    function list() internal pure returns (address[] memory tokens, MortiseDepositRouter.Feed[] memory feeds) {
        tokens = new address[](37);
        feeds = new MortiseDepositRouter.Feed[](37);
        // ETH: ETH / USD
        tokens[0] = 0x0000000000000000000000000000000000000000;
        feeds[0] = MortiseDepositRouter.Feed(0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9, 26 hours, false);
        // USDG: USDG / USD
        tokens[1] = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168;
        feeds[1] = MortiseDepositRouter.Feed(0x61B7e5650328764B076A108EFF5fa7282a1B9aD2, 26 hours, false);
        // DELL: Robinhood DELL-USD
        tokens[2] = 0x941AE714EC6D8130c7B75d67160Ca08f1e7d11Dd;
        feeds[2] = MortiseDepositRouter.Feed(0x1C6c8cADBe02E19129c39dDB92281cE4c0bf206b, 4 days, true);
        // SPCX: Robinhood SPCX / USD
        tokens[3] = 0x4a0E65A3EcceC6dBe60AE065F2e7bb85Fae35eEa;
        feeds[3] = MortiseDepositRouter.Feed(0xB265810950ba6c5C0Ff821c9963014a56fD8Bffb, 4 days, true);
        // SPY: Robinhood SPY / USD
        tokens[4] = 0x117cc2133c37B721F49dE2A7a74833232B3B4C0C;
        feeds[4] = MortiseDepositRouter.Feed(0x319724394D3A0e3669269846abE664Cd621f9f6A, 4 days, true);
        // QQQ: Robinhood QQQ / USD
        tokens[5] = 0xD5f3879160bc7c32ebb4dC785F8a4F505888de68;
        feeds[5] = MortiseDepositRouter.Feed(0x80901d846d5D7B030F26B480776EE3b29374C2ae, 4 days, true);
        // TSM: Robinhood TSM / USD
        tokens[6] = 0x58FfE4a942d3885bAa22D7520691F611EF09e7AA;
        feeds[6] = MortiseDepositRouter.Feed(0x874cF94aa8eC88Fd9560094dD065f2fB3E41Fc2F, 4 days, true);
        // INTC: Robinhood INTC / USD
        tokens[7] = 0xc72b96e0E48ecd4DC75E1e45396e26300BC39681;
        feeds[7] = MortiseDepositRouter.Feed(0x3f390C5C24628Ac7C489515402235FeAD71D1913, 4 days, true);
        // MSFT: Robinhood MSFT / USD
        tokens[8] = 0xe93237C50D904957Cf27E7B1133b510C669c2e74;
        feeds[8] = MortiseDepositRouter.Feed(0x45C3C877C15E6BA2EBB19eA114Ea508d14C1Af2E, 4 days, true);
        // RGTI: Robinhood RGTI / USD
        tokens[9] = 0x284358abc07F9359f19f4b5b4aC91901Be2597Ba;
        feeds[9] = MortiseDepositRouter.Feed(0x2A045cF1C49c61c166C036d2f06FA2D2d984f765, 4 days, true);
        // META: Robinhood META / USD
        tokens[10] = 0xc0D6457C16Cc70d6790Dd43521C899C87ce02f35;
        feeds[10] = MortiseDepositRouter.Feed(0x7C38C00C30BEe9378381E7B6135d7283356D71b1, 4 days, true);
        // SNDK: Robinhood SNDK (24/7)
        tokens[11] = 0xB90A19fF0Af67f7779afF50A882A9CfF42446400;
        feeds[11] = MortiseDepositRouter.Feed(0x7FA2c251b345b8492C039a59a42b38603a05Ed9b, 26 hours, true);
        // AMZN: Robinhood AMZN / USD
        tokens[12] = 0x12f190a9F9d7D37a250758b26824B97CE941bF54;
        feeds[12] = MortiseDepositRouter.Feed(0xD5a1508ceD74c084eBf3cBe853e2C968fB2a651C, 4 days, true);
        // CRCL: Robinhood CRCL / USD
        tokens[13] = 0xdF0992E440dD0be65BD8439b609d6D4366bf1CB5;
        feeds[13] = MortiseDepositRouter.Feed(0x6652eDf64bA3731C4F2D3ce821A0Fb1f1f6b482a, 4 days, true);
        // USAR: Robinhood USAR-USD
        tokens[14] = 0xd917B029C761D264c6A312BBbcDA868658eF86a6;
        feeds[14] = MortiseDepositRouter.Feed(0xA994d3684e8400A6c8078226925779FdeE682DD9, 4 days, true);
        // GOOGL: Robinhood GOOGL (24/7)
        tokens[15] = 0x2e0847E8910a9732eB3fb1bb4b70a580ADAD4FE3;
        feeds[15] = MortiseDepositRouter.Feed(0x53e040D2C8c9278cBc4b702328aC652068a0E063, 26 hours, true);
        // SGOV: Robinhood SGOV-USD
        tokens[16] = 0x92FD66527192E3e61d4DDd13322Aa222DE86F9B5;
        feeds[16] = MortiseDepositRouter.Feed(0xa0DF4ee0fFf975306345875E3548Fcc519577A11, 4 days, true);
        // BABA: Robinhood BABA / USD
        tokens[17] = 0xad25Ac6C84D497db898fa1E8387bf6Af3532a1c4;
        feeds[17] = MortiseDepositRouter.Feed(0x62Cc8F9b5f56a33c9C8A60c8B92779f523c4E984, 4 days, true);
        // CLSK: Robinhood CLSK / USD
        tokens[18] = 0xcBB95BBF36099d34dA091dc6Fa6F49EfA257Cee3;
        feeds[18] = MortiseDepositRouter.Feed(0x810c12D3a554Bc47fd39597Fe3b3AAC4941F50eF, 4 days, true);
        // PLTR: Robinhood PLTR / USD
        tokens[19] = 0x894E1EC2D74FFE5AEF8Dc8A9e84686acCB964F2A;
        feeds[19] = MortiseDepositRouter.Feed(0x820ABedFF239034956B7A9d2F0a331f9F075eB4c, 4 days, true);
        // MU: Robinhood MU / USD
        tokens[20] = 0xfF080c8ce2E5feadaCa0Da81314Ae59D232d4afD;
        feeds[20] = MortiseDepositRouter.Feed(0x425EEFdCf05ed6526C3cE61Af99429A228a6d596, 4 days, true);
        // RKLB: Robinhood RKLB / USD
        tokens[21] = 0x3b14C39E89D60D627b42a1A4CA45b5bb45Fc12e2;
        feeds[21] = MortiseDepositRouter.Feed(0x045477BF65Aef6f4F2386ad0164579e48381CC74, 4 days, true);
        // CRWV: Robinhood CRWV / USD
        tokens[22] = 0x5f10A1C971B69e47e059e1dC91901B59b3fB49C3;
        feeds[22] = MortiseDepositRouter.Feed(0xe1b3aABCAFAd1c94708dc1367dcfF8Aa4407487C, 4 days, true);
        // AMD: Robinhood AMD / USD
        tokens[23] = 0x86923f96303D656E4aa86D9d42D1e57ad2023fdC;
        feeds[23] = MortiseDepositRouter.Feed(0x943A29E7ae51A4798823ca9eEd2ed533B2A22C72, 4 days, true);
        // EWY: Robinhood EWY / USD
        tokens[24] = 0x7f0aBeF0C07280F82c6a08ead09dEd6BAE2C13Fc;
        feeds[24] = MortiseDepositRouter.Feed(0xEFdf54610B62A7753Ec30bDc380847c12D32e1D1, 4 days, true);
        // NVDA: Robinhood NVDA (24/7)
        tokens[25] = 0xd0601CE157Db5bdC3162BbaC2a2C8aF5320D9EEC;
        feeds[25] = MortiseDepositRouter.Feed(0x321A36e441DfBadA01Aa6f9884F14a344E133D1F, 26 hours, true);
        // USO: Robinhood USO / USD
        tokens[26] = 0xa30FA36Db767ad9eD3f7a60fC79526fB4d56D344;
        feeds[26] = MortiseDepositRouter.Feed(0x75a9c76Ef439e2C7c2E5a34Ab105EcFe3766431c, 4 days, true);
        // COIN: Robinhood COIN / USD
        tokens[27] = 0x6330D8C3178a418788dF01a47479c0ce7CCF450b;
        feeds[27] = MortiseDepositRouter.Feed(0xA3a468A452940B7D6b69991207B508c609a98Ef2, 4 days, true);
        // NBIS: Robinhood NBIS / USD
        tokens[28] = 0x9D9c6684F596F66a64C030B93A886D51Fd4D7931;
        feeds[28] = MortiseDepositRouter.Feed(0xE1D87B116Ba0fe898998f1D140339D1fA1E09705, 4 days, true);
        // IONQ: Robinhood IONQ / USD
        tokens[29] = 0x558378E000D634A36593E338eBacdd6207640EfE;
        feeds[29] = MortiseDepositRouter.Feed(0x22EfeC4919baf55F360E0EDee4AbEB26DE4971eb, 4 days, true);
        // ORCL: Robinhood ORCL / USD
        tokens[30] = 0xb0992820E760d836549ba69BC7598b4af75dEE03;
        feeds[30] = MortiseDepositRouter.Feed(0x0e6a64a2B58A6693a531E6c555f3A5d042eEA844, 4 days, true);
        // AAPL: Robinhood AAPL / USD
        tokens[31] = 0xaF3D76f1834A1d425780943C99Ea8A608f8a93f9;
        feeds[31] = MortiseDepositRouter.Feed(0x6B22A786bAa607d76728168703a39Ea9C99f2cD0, 4 days, true);
        // GME: Robinhood GME / USD
        tokens[32] = 0x1b0E319c6A659F002271B69dB8A7df2F911c153E;
        feeds[32] = MortiseDepositRouter.Feed(0x27C71df6A64fB476468EdF256CF72c038baB5B67, 4 days, true);
        // MSTR: Robinhood MSTR / USD
        tokens[33] = 0xec262a75e413fAfD0dF80480274532C79D42da09;
        feeds[33] = MortiseDepositRouter.Feed(0x396118bdFB181e6240E74D243F266B061c0edc3D, 4 days, true);
        // TSLA: Robinhood TSLA (24/7)
        tokens[34] = 0x322F0929c4625eD5bAd873c95208D54E1c003b2d;
        feeds[34] = MortiseDepositRouter.Feed(0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37, 26 hours, true);
        // SLV: Robinhood SLV / USD
        tokens[35] = 0x411eFb0E7f985935DAec3D4C3ebaEa0d0AD7D89f;
        feeds[35] = MortiseDepositRouter.Feed(0x209b73908e92Ae021826eD79609845451Ecba2ce, 4 days, true);
        // ASML: Robinhood ASML / USD
        tokens[36] = 0x47F93d52cBeC7C6D2CfC080e154002370a60dAEA;
        feeds[36] = MortiseDepositRouter.Feed(0xB4106147E8cce40b7d46124090d373A71b70f87D, 4 days, true);
    }
}
