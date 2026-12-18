import { appTasks } from '@ohos/hvigor-ohos-plugin';
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const signingFile = join(__dirname, 'signing.local.json');

function signingOverrides() {
    if (!existsSync(signingFile)) return {};
    try {
        // Hvigor overrides accept only type and material, unlike build-profile signing entries.
        const { type, material } = JSON.parse(readFileSync(signingFile, 'utf8'));
        return { signingConfig: { type, material } };
    } catch {
        // A JSON parse error can include part of a password.
        throw new Error('Cannot read signing.local.json. Check its permissions and JSON syntax.');
    }
}

export default {
    system: appTasks,  /* Built-in plugin of Hvigor. It cannot be modified. */
    config: { ohos: { overrides: signingOverrides() } },
    plugins:[]         /* Custom plugin to extend the functionality of Hvigor. */
}
