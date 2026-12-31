use resvg::{tiny_skia, usvg};
use std::{io::Write, time::Instant};

fn main() {
    let svg = std::fs::read(std::env::args().nth(1).unwrap()).unwrap();
    let render = || {
        let tree = usvg::Tree::from_data(&svg, &Default::default(), &Default::default()).unwrap();
        let size = tree.size();
        let mut pm =
            tiny_skia::Pixmap::new(size.width().ceil() as u32, size.height().ceil() as u32)
                .unwrap();
        resvg::render(&tree, tiny_skia::Transform::identity(), &mut pm.as_mut());
        pm
    };
    let pm = render();
    std::io::stdout().write_all(pm.data()).unwrap();
    let (w, h) = (pm.width(), pm.height());
    drop(pm);
    let mut times = [0; 7];
    for t in &mut times {
        let start = Instant::now();
        let mut n = 0;
        loop {
            std::hint::black_box(render());
            n += 1;
            let ns = start.elapsed().as_nanos();
            if ns >= 10_000_000 {
                *t = ns / n;
                break;
            }
        }
    }
    times.sort();
    eprintln!("{} {} {}", w, h, times[3]);
}
