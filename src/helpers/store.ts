import { syncedStore, getYjsDoc } from "@syncedstore/core";
import { WebrtcProvider } from "y-webrtc";

type Page = {
    id: string;
    title: string;
    content: "xml";
    createdAt: Date;
    updatedAt: Date;
    parent: string;
    order: number;
};

type Store = {
    pages: Page[];
};

export const store = syncedStore<Store>({ pages: [] });

// Create a document that syncs automatically using Y-WebRTC
const doc = getYjsDoc(store);
export const webrtcProvider = new WebrtcProvider("synced--store-plain", doc);

export const disconnect = () => webrtcProvider.disconnect();
export const connect = () => webrtcProvider.connect();
