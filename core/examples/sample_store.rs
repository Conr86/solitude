//! Writes a store of sample writing, for screenshots and for trying the app
//! without touching real writing. `scripts/screenshot.sh` uses it.
//!
//! Usage: cargo run -p solitude-core --example sample_store -- <store.db>
//!
//! The store must not exist yet. Prints `key=value` lines: tree IDs for the
//! app's preferences, and where to put the caret in the chapter it shows.

use solitude_core::{NodeKind, Store, WorkspaceTree};

const CH1: &str = "\
The light at Harrow Point had been lit every night for a hundred and forty years, and Wren Fenwick had lit it for the last six of them.
She kept the log the way her father had kept it: the hour of lighting, the state of the sea, the ships that passed and the ships that didn't. Nobody read it. The Board had stopped sending inspectors before she was born.
***
On the night the bell rang, she was trimming the wick.";

const CH2: &str = "\
# Low Water
The tide went out further than Wren had ever seen it go. By dawn the flats ran all the way to the Marrow rocks, a mile of grey mud shining like the back of some enormous animal asleep.
She stood at the foot of the tower with her boots in her hand and watched the gulls work the shallows. Somewhere out there, past the last of the channel markers, something dark and square sat in the mud where no rock had ever been.
“You’re not going out there,” said Tam, from the doorway of the keeper’s cottage. He had a mug of tea in each hand and the look of a man who already knew he had lost the argument.
“It’s an hour to the turn.”
“It’s an hour to the turn *if the almanac is right*, and the almanac also said it would be a mild winter.”
She took the tea from him and drank half of it, because it was there and because it was easier than answering. The mud steamed faintly in the cold. Out on the flats, the dark shape caught the low sun and gave back a dull green gleam, the colour of old bronze.
“That’s the bell,” Tam said quietly. “Isn’t it.”
**The Drowned Bell of Marrow.** Every child on the coast knew the story: how the chapel had gone into the sea in the great storm of 1782, bell and all, and how on certain nights you could hear it ringing under the water, calling the drowned home.
Wren had never believed it. But she had heard *something* last night, through the roar of the wind, and she had written it in the log before she could talk herself out of it.
“Hold my boots,” she said.
***
The mud took her to the ankles, then to the shin. Each step came free with a sound like a kiss. Behind her, Harrow Point grew small and white against the sky, and the lamp in the tower, unlit, looked like a closed eye.";

const CH3: &str = "\
The bell was larger than she had imagined, and it was not alone.
Around it, half-sunk in the silt, lay the bones of the chapel: a doorway with no wall, a run of carved stone that had once been a step, and a slate the size of a tabletop with letters cut into it that the sea had not quite worn away.";

const CH4: &str = "\
By the time the tide turned, the whole village knew. Mrs Ashdown from the post office came down with a camera, and the vicar came down with a frown, and old Elias Fenwick came down with nothing at all except a walking stick and a long, unreadable look at his granddaughter.";

const CH5: &str = "\
That night the sea came back in, and it brought the bell with it.";

const OUTLINE: &str = "\
# Outline
**Act one.** Wren keeps the light alone after her father’s death. The unusual low tide reveals the chapel ruins and the bell.
**Act two.** The village argues about raising the bell. Elias knows more than he says. Tam’s loyalties are tested.
**Act three.** The great spring tide. Wren lights the lamp one last time.";

const CHARACTERS: &str = "\
# Characters
**Wren Fenwick.** Keeper of the Harrow Point light. Thirty-one. Stubborn, practical, secretly superstitious.
**Tam Ashdown.** Fisherman, Wren’s oldest friend. Wants her to leave the light.
**Elias Fenwick.** Wren’s grandfather. Was keeper before her father.";

const HARROW: &str = "\
A headland on the Saltmarsh Coast, with a lighthouse first lit in 1786. The keeper’s cottage sits at the foot of the tower.";

const TIDES: &str = "\
Spring tides twice a month. Once a generation, an equinoctial low uncovers the Marrow flats as far as the rocks.";

const BELL: &str = "\
The chapel of St Brannoc stood on the Marrow rocks until the storm of 1782. Its bell was never recovered.";

const VILLAGE: &str = "\
Harrow village: forty houses, a post office, a chapel of ease, and the Anchor.";

const ORCHARD: &str = "The orchard had been glass for as long as anyone could remember.";

const STORY: &str = "Every Thursday the ferryman counted his passengers twice.";

fn main() {
    let path = std::env::args()
        .nth(1)
        .expect("usage: sample_store <store.db>");
    assert!(
        !std::path::Path::new(&path).exists(),
        "{path} already exists"
    );
    pollster::block_on(seed(path));
}

/// Adds a document at the end of `parent`, with `text`.
async fn doc(store: &Store, tree: &WorkspaceTree, title: &str, parent: &str, text: &str) -> String {
    let id = tree
        .create(
            NodeKind::Document,
            title.into(),
            Some(parent.into()),
            u64::MAX,
        )
        .await
        .unwrap();
    let node = tree.nodes().into_iter().find(|n| n.id == id).unwrap();
    let d = store.open_document(node.doc_id.unwrap()).await.unwrap();
    d.splice(0, 0, text.into()).unwrap();
    id
}

async fn seed(path: String) {
    let store = Store::open(path).await.unwrap();
    let ws = store.create_workspace("Writing".into()).await.unwrap();
    let tree = store.open_workspace(ws.id).await.unwrap();
    let top = |kind, title: &str| tree.create(kind, title.into(), None, u64::MAX);

    let project = top(NodeKind::Project, "The Drowned Bell").await.unwrap();
    let orchard = top(NodeKind::Project, "The Glass Orchard").await.unwrap();
    let shorts = top(NodeKind::Folder, "Short Stories").await.unwrap();
    let world = top(NodeKind::World, "The Saltmarsh Coast").await.unwrap();

    let mut chapters = Vec::new();
    for (title, text) in [
        ("The Keeper’s Log", CH1),
        ("Low Water", CH2),
        ("St Brannoc’s", CH3),
        ("Spectators", CH4),
        ("The Turn", CH5),
    ] {
        let id = doc(&store, &tree, title, &project, text).await;
        tree.set_in_manuscript(id.clone(), true).unwrap();
        chapters.push(id);
    }
    for (title, text) in [("Outline", OUTLINE), ("Characters", CHARACTERS)] {
        let id = doc(&store, &tree, title, &project, text).await;
        tree.set_in_manuscript(id, false).unwrap();
    }
    tree.set_world(project.clone(), Some(world.clone()))
        .unwrap();

    let places = tree
        .create(
            NodeKind::Folder,
            "Places".into(),
            Some(world.clone()),
            u64::MAX,
        )
        .await
        .unwrap();
    doc(&store, &tree, "Harrow Point", &places, HARROW).await;
    doc(&store, &tree, "Harrow Village", &places, VILLAGE).await;
    doc(&store, &tree, "St Brannoc’s Chapel", &places, BELL).await;
    doc(&store, &tree, "Tides & Weather", &world, TIDES).await;

    doc(&store, &tree, "Chapter One", &orchard, ORCHARD).await;
    doc(&store, &tree, "The Ferryman", &shorts, STORY).await;

    store.flush().await.unwrap();

    // In the line of dialogue near the top of "Low Water", so the heading
    // stays in view and that paragraph is the one at full strength.
    let line = CH2.find("“You’re not going").unwrap();
    let caret = CH2[..line].encode_utf16().count() + 40;

    println!("project={project}");
    println!("chapter={}", chapters[1]);
    println!("world={world}");
    println!("places={places}");
    println!("caret={caret}");
}
