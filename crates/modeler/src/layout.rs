//! Automatic layout: parents in the left columns, children to their right
//! (a longest-path layering of the foreign-key graph), each column stacked
//! top to bottom. A model that would become too tall or wide that way is
//! split into its connected parts, which are packed side by side, schema by
//! schema. Card sizes mirror the canvas in the desktop app.

use std::collections::{BTreeMap, HashMap};

use crate::model::{Cardinality, DataModel, Point};

pub const CARD_WIDTH: f64 = 240.0;
pub const CARD_HEADER: f64 = 36.0;
pub const CARD_ROW: f64 = 24.0;
pub const CARD_PADDING: f64 = 8.0;
pub const GAP_X: f64 = 120.0;
pub const GAP_Y: f64 = 48.0;
pub const GRID: f64 = 16.0;

pub fn card_height(columns: usize) -> f64 {
    CARD_HEADER + CARD_ROW * columns.max(1) as f64 + CARD_PADDING
}

pub(crate) fn snap(v: f64) -> f64 {
    (v / GRID).round() * GRID
}

/// A model laid out as one graph is shown so while it is no larger.
const MAX_HEIGHT: f64 = 6_000.0;
const MAX_WIDTH: f64 = 20_000.0;
/// Of larger models: where a layer goes on in another column.
const WRAP_HEIGHT: f64 = 3_000.0;

/// Cards with their places, from (0, 0) on.
struct Block {
    cards: Vec<(usize, f64, f64)>,
    width: f64,
    height: f64,
}

pub fn auto_layout(model: &mut DataModel) {
    let heights: Vec<f64> = model
        .entities
        .iter()
        .map(|e| card_height(e.columns.len()))
        .collect();
    let index: HashMap<&str, usize> = model
        .entities
        .iter()
        .enumerate()
        .map(|(i, e)| (e.id.as_str(), i))
        .collect();
    let edges: Vec<(usize, usize)> = model
        .relationships
        .iter()
        .filter(|r| r.cardinality != Cardinality::ManyToMany)
        .filter_map(|r| {
            Some((
                *index.get(r.parent.as_str())?,
                *index.get(r.child.as_str())?,
            ))
        })
        .filter(|(p, c)| p != c)
        .collect();
    let layers = layers(heights.len(), &edges);
    let whole = one_graph(&layers, &heights);
    let block = if whole.height <= MAX_HEIGHT && whole.width <= MAX_WIDTH {
        whole
    } else {
        packed(model, &edges, &layers, &heights)
    };
    for (i, x, y) in block.cards {
        model.entities[i].position = Point {
            x: snap(x),
            y: snap(y),
        };
    }
}

/// The tables of every layer: a longest-path layering, each layer ordered by
/// the average row of its tables' parents to reduce crossings.
fn layers(n: usize, edges: &[(usize, usize)]) -> Vec<Vec<usize>> {
    // Longest path from a root, bounded by n iterations so cycles terminate.
    let mut layer = vec![0usize; n];
    for _ in 0..n {
        let mut changed = false;
        for &(p, c) in edges {
            if layer[c] < layer[p] + 1 && layer[p] + 1 < n.max(1) {
                layer[c] = layer[p] + 1;
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }
    let mut parents: Vec<Vec<usize>> = vec![Vec::new(); n];
    for &(p, c) in edges {
        parents[c].push(p);
    }
    let mut layers: Vec<Vec<usize>> = Vec::new();
    for i in 0..n {
        if layers.len() <= layer[i] {
            layers.resize(layer[i] + 1, Vec::new());
        }
        layers[layer[i]].push(i);
    }
    let mut row_of = vec![0.0f64; n];
    for (li, tables) in layers.iter_mut().enumerate() {
        if li > 0 {
            tables.sort_by_cached_key(|&i| {
                let rows = parents[i].iter().map(|&p| row_of[p]);
                let average = if parents[i].is_empty() {
                    f64::MAX
                } else {
                    rows.sum::<f64>() / parents[i].len() as f64
                };
                (Row(average), i)
            });
        }
        for (row, &i) in tables.iter().enumerate() {
            row_of[i] = row as f64;
        }
    }
    layers
}

/// A number that can be a sort key.
#[derive(PartialEq)]
struct Row(f64);

impl Eq for Row {}

impl PartialOrd for Row {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        Some(self.cmp(other))
    }
}

impl Ord for Row {
    fn cmp(&self, other: &Self) -> std::cmp::Ordering {
        self.0.total_cmp(&other.0)
    }
}

/// One column for every layer, whatever its height.
fn one_graph(layers: &[Vec<usize>], heights: &[f64]) -> Block {
    let mut block = Block {
        cards: Vec::new(),
        width: 0.0,
        height: 0.0,
    };
    for (li, layer) in layers.iter().enumerate() {
        let x = li as f64 * (CARD_WIDTH + GAP_X);
        let mut y = 0.0;
        for &i in layer {
            block.cards.push((i, x, y));
            y += heights[i] + GAP_Y;
        }
        block.width = x + CARD_WIDTH;
        block.height = block.height.max(y - GAP_Y);
    }
    block
}

/// Many tables: every group of connected tables is a block, a table without
/// relationships is one of its own, and the blocks of a schema stay together.
fn packed(
    model: &DataModel,
    edges: &[(usize, usize)],
    layers: &[Vec<usize>],
    heights: &[f64],
) -> Block {
    let n = heights.len();
    // Connected tables, by the smallest index among them.
    let mut group: Vec<usize> = (0..n).collect();
    fn root(group: &mut [usize], mut i: usize) -> usize {
        while group[i] != i {
            group[i] = group[group[i]];
            i = group[i];
        }
        i
    }
    for &(a, b) in edges {
        let (a, b) = (root(&mut group, a), root(&mut group, b));
        group[a.max(b)] = a.min(b);
    }
    let mut parts: BTreeMap<usize, Vec<Vec<usize>>> = BTreeMap::new();
    for layer in layers {
        let mut here: BTreeMap<usize, Vec<usize>> = BTreeMap::new();
        for &i in layer {
            here.entry(root(&mut group, i)).or_default().push(i);
        }
        for (g, tables) in here {
            parts.entry(g).or_default().push(tables);
        }
    }
    let mut schemas: BTreeMap<&str, Vec<Block>> = BTreeMap::new();
    for (first, layers) in parts {
        let schema = model.entities[first].schema.as_deref().unwrap_or_default();
        let block = wrapped(&layers, heights);
        schemas.entry(schema).or_default().push(block);
    }
    shelves(schemas.into_values().map(shelves).collect())
}

/// Connected tables: a layer goes on in another column at [`WRAP_HEIGHT`],
/// and the layers in another band at [`MAX_WIDTH`].
fn wrapped(layers: &[Vec<usize>], heights: &[f64]) -> Block {
    let mut block = Block {
        cards: Vec::new(),
        width: 0.0,
        height: 0.0,
    };
    let (mut x, mut top) = (0.0, 0.0);
    for layer in layers {
        let mut y = 0.0;
        for (n, &i) in layer.iter().enumerate() {
            if n > 0 && y + heights[i] > WRAP_HEIGHT {
                x += CARD_WIDTH + GAP_X;
                y = 0.0;
            }
            if y == 0.0 && x + CARD_WIDTH > MAX_WIDTH {
                x = 0.0;
                top = block.height + 2.0 * GAP_Y;
            }
            block.cards.push((i, x, top + y));
            block.width = block.width.max(x + CARD_WIDTH);
            block.height = block.height.max(top + y + heights[i]);
            y += heights[i] + GAP_Y;
        }
        x += CARD_WIDTH + GAP_X;
    }
    block
}

/// Blocks side by side in rows, the tall ones first, toward the shape of a
/// screen.
fn shelves(mut blocks: Vec<Block>) -> Block {
    blocks.sort_by(|a, b| b.height.total_cmp(&a.height));
    let area: f64 = blocks
        .iter()
        .map(|b| (b.width + GAP_X) * (b.height + GAP_Y))
        .sum();
    let widest = blocks.iter().map(|b| b.width).fold(0.0, f64::max);
    let limit = widest.max((area * 1.6).sqrt());
    let mut out = Block {
        cards: Vec::new(),
        width: 0.0,
        height: 0.0,
    };
    let (mut x, mut y) = (0.0, 0.0);
    for b in blocks {
        if x > 0.0 && x + b.width > limit {
            x = 0.0;
            y = snap(out.height + GAP_Y);
        }
        out.cards
            .extend(b.cards.iter().map(|&(i, cx, cy)| (i, x + cx, y + cy)));
        out.width = out.width.max(x + b.width);
        out.height = out.height.max(y + b.height);
        x = snap(x + b.width + GAP_X);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests_support::shop;

    #[test]
    fn parents_are_left_of_children_and_cards_do_not_overlap() {
        let mut m = shop();
        m.entities.reverse();
        auto_layout(&mut m);
        let c = m.entity("e1").expect("customers").position;
        let o = m.entity("e2").expect("orders").position;
        assert!(c.x < o.x);
        assert_eq!(c.x % GRID, 0.0);

        // Unrelated tables stack in one column without overlapping.
        m.relationships.clear();
        auto_layout(&mut m);
        let a = &m.entities[0];
        let b = &m.entities[1];
        assert_eq!(a.position.x, b.position.x);
        assert!(b.position.y >= a.position.y + card_height(a.columns.len()));
    }

    #[test]
    fn cycles_terminate() {
        let mut m = shop();
        let mut back = m.relationships[0].clone();
        back.id = "r9".into();
        std::mem::swap(&mut back.parent, &mut back.child);
        m.relationships.push(back);
        auto_layout(&mut m);
    }

    /// Unrelated tables no longer make one endless column.
    #[test]
    fn many_tables_are_packed_schema_by_schema() {
        let mut m = shop();
        for n in 0..200 {
            let mut e = m.entities[0].clone();
            e.id = format!("x{n}");
            e.schema = Some(if n % 2 == 0 { "a" } else { "b" }.into());
            m.entities.push(e);
        }
        auto_layout(&mut m);
        let bounds = |schema: &str| {
            let of = m
                .entities
                .iter()
                .filter(|e| e.schema.as_deref() == Some(schema));
            let xs: Vec<(f64, f64)> = of.map(|e| (e.position.x, e.position.y)).collect();
            let least = |f: fn(&(f64, f64)) -> f64| xs.iter().map(f).fold(f64::MAX, f64::min);
            let most = |f: fn(&(f64, f64)) -> f64| xs.iter().map(f).fold(0.0, f64::max);
            (least(|p| p.0), least(|p| p.1), most(|p| p.0), most(|p| p.1))
        };
        let (a, b) = (bounds("a"), bounds("b"));
        assert!(
            a.2 < b.0 || b.2 < a.0 || a.3 < b.1 || b.3 < a.1,
            "{a:?} {b:?}"
        );
        let (width, height) = (a.2.max(b.2), a.3.max(b.3));
        assert!(width < 8_000.0 && height < 8_000.0, "{width} x {height}");
        let shop = |id: &str| m.entity(id).expect("table").position;
        assert!(shop("e1").x < shop("e2").x, "parents stay to the left");
    }
}
