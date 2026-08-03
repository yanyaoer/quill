const menuID = "play-bilibili-link";

async function installMenu() {
    await browser.contextMenus.removeAll();
    browser.contextMenus.create({
        id: menuID,
        title: "Bili 播放",
        contexts: ["link"],
        targetUrlPatterns: [
            "https://bilibili.com/*",
            "https://*.bilibili.com/*",
            "https://b23.tv/*",
            "https://*.b23.tv/*",
        ],
    });
}

void installMenu().catch((error) => console.error("Failed to install Bili menu", error));

browser.contextMenus.onClicked.addListener((info) => {
    if (info.menuItemId !== menuID || typeof info.linkUrl !== "string") {
        return;
    }
    void browser.runtime.sendNativeMessage("com.yanyao.quill", {
        action: "playBili",
        url: info.linkUrl,
    }).catch((error) => console.error("Failed to request Bili playback", error));
});
