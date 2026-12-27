//! Models of the size of real databases. The times are generous: they catch
//! work that grows with the square of the tables, not a slow machine.

use std::time::{Duration, Instant};

use hds_modeler::*;

/// `n` tables of `columns` columns in schemas of 100; every table but each
/// tenth refers to an earlier one.
fn model(n: usize, columns: usize) -> DataModel {
    let mut m = DataModel::new("big", "Big", Dialect::Postgres);
    for i in 0..n {
        let mut e = Entity {
            schema: Some(format!("s{}", i / 100)),
            ..Entity::new(format!("e{i}"), format!("table_{i}"))
        };
        for c in 0..columns {
            e.columns.push(Column {
                primary_key: c == 0,
                nullable: c > 0,
                native: Some(Dialect::Postgres),
                ..Column::new(
                    format!("e{i}c{c}"),
                    if c == 0 {
                        "id".into()
                    } else {
                        format!("column_{c}")
                    },
                    if c == 0 {
                        "bigint"
                    } else {
                        "character varying(80)"
                    },
                )
            });
        }
        if i % 10 != 0 {
            let parent = i / 10 * 10;
            e.columns[1].data_type = "bigint".into();
            m.relationships.push(Relationship {
                name: format!("fk_{i}"),
                columns: vec![ColumnPair {
                    parent: format!("e{parent}c0"),
                    child: format!("e{i}c1"),
                }],
                ..Relationship::new(format!("r{i}"), format!("e{parent}"), format!("e{i}"))
            });
        }
        m.entities.push(e);
    }
    m
}

fn within<T>(limit: Duration, what: &str, f: impl FnOnce() -> T) -> T {
    let start = Instant::now();
    let out = f();
    let took = start.elapsed();
    println!("{what}: {took:?}");
    assert!(took < limit, "{what} took {took:?}");
    out
}

#[test]
fn seven_hundred_tables_are_compared() {
    let live = model(700, 30);
    let mut m = live.clone();
    // Ids and order have no meaning between two models.
    for e in &mut m.entities {
        e.id.insert(0, 'm');
        for c in &mut e.columns {
            c.id.insert(0, 'm');
        }
    }
    for r in &mut m.relationships {
        r.parent.insert(0, 'm');
        r.child.insert(0, 'm');
        for p in &mut r.columns {
            p.parent.insert(0, 'm');
            p.child.insert(0, 'm');
        }
    }
    m.entities.reverse();
    let limit = Duration::from_secs(20);
    let plan = within(limit, "compare 700 equal tables", || {
        diff(&m, &live, DiffOptions::default()).expect("valid")
    });
    assert!(plan.is_empty(), "{:?}", plan.manual.first());
    for e in &mut m.entities {
        e.columns[2].data_type = "text".into();
        e.columns
            .push(Column::new(format!("{}x", e.id), "extra", "integer"));
    }
    m.relationships.pop();
    let plan = within(limit, "compare 700 changed tables", || {
        diff(&m, &live, DiffOptions::default()).expect("valid")
    });
    assert_eq!(plan.steps.len(), 1_401);
    assert!(!plan.has_destructive());
    within(limit, "DDL of 700 tables", || {
        generate_ddl(&m).expect("valid")
    });
    within(limit, "suggestions for 700 tables", || {
        suggest_relationships(&m)
    });
}

/// No two cards touch, and all lie where the canvas can show them.
fn check_places(m: &DataModel) {
    let mut cards: Vec<(f64, f64, f64)> = m
        .entities
        .iter()
        .map(|e| {
            let p = e.position;
            (p.x, p.y, p.y + card_height(e.columns.len()))
        })
        .collect();
    cards.sort_by(|a, b| a.0.total_cmp(&b.0).then(a.1.total_cmp(&b.1)));
    for (i, a) in cards.iter().enumerate() {
        assert!(a.0 >= 0.0 && a.1 >= 0.0);
        assert!(a.0 + CARD_WIDTH < 100_000.0 && a.2 < 100_000.0, "{a:?}");
        for b in cards[i + 1..].iter().take_while(|b| b.0 < a.0 + CARD_WIDTH) {
            assert!(b.1 >= a.2 || a.1 >= b.2, "{a:?} and {b:?} overlap");
        }
    }
}

#[test]
fn layouts_of_every_size_have_no_overlaps() {
    for n in [1, 2, 9, 100, 1_000, 5_000] {
        let mut m = model(n, 12);
        within(Duration::from_secs(20), &format!("layout of {n}"), || {
            auto_layout(&mut m)
        });
        check_places(&m);
        // Without relationships, and with tables of different sizes.
        m.relationships.clear();
        for (i, e) in m.entities.iter_mut().enumerate() {
            e.columns.truncate(1 + i % 12);
        }
        auto_layout(&mut m);
        check_places(&m);
    }
}

#[test]
fn chains_and_circles_of_five_thousand_tables_are_laid_out() {
    let mut m = model(5_000, 3);
    m.relationships = (1..5_000)
        .map(|i| Relationship::new(format!("r{i}"), format!("e{}", i - 1), format!("e{i}")))
        .collect();
    within(Duration::from_secs(20), "a chain of 5,000", || {
        auto_layout(&mut m)
    });
    check_places(&m);
    m.relationships
        .push(Relationship::new("back", "e4999", "e0"));
    within(Duration::from_secs(60), "a circle of 5,000", || {
        auto_layout(&mut m)
    });
    check_places(&m);
}
