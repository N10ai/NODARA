import { open } from './inventory-ledger.js?v=20261228-stockcore1';
const previous=window.nodaraInventoryExplorer||{};
window.nodaraInventoryExplorer={...previous,list:open};
window.nodaraInventoryLedger={open};
