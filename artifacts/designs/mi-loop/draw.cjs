// Mimi Remote · B, v1. No fonts, SVG templates or third-party packages.
const fs = require('node:fs')
const path = require('node:path')
const assert = require('node:assert/strict')
const m = require('./mimi-b.json')

function evaluate(matrix, u) {
  return matrix.map(([a,b,c,d]) => a + u*(b + u*(c + d*u)))
}
function position(t) {
  if (!(t >= 0 && t <= 7)) throw new RangeError('t must lie in [0,7]')
  const i = Math.min(6, Math.floor(t))
  return evaluate(m.curves[i], t-i)
}
function onCanvas([x,y]) {
  const {center:[cx,cy],scale,shearX} = m.transform
  return [cx+scale*(x+shearX*y), cy+scale*y]
}
// Exact basis change from a + bu + cu² + du³ to four Bézier controls.
function bezier(matrix) {
  const rows = matrix.map(([a,b,c,d]) => [a, a+b/3, a+(2*b+c)/3, a+b+c+d])
  return [0,1,2,3].map(j => [rows[0][j],rows[1][j]])
}
const offset = sign => m.curves[5].map((row,i) =>
  row.map((v,j) => v+sign*m.hookOffset[i][j]))
const pt = p => p.join(' ')
const coords = controls => controls.map(pt).join(' ')
const circle = ([x,y],r) => '<circle cx="'+x+'" cy="'+y+'" r="'+r+'"/>'

function svg(mode) {
  const [paper,ink] = m.colors[mode]
  const {center,scale,shearX} = m.transform
  const {pixels,units,stroke,dot,capRadius} = m
  const transform = 'translate('+pt(center)+') scale('+scale+') matrix(1 0 '+shearX+' 1 0 0)'
  let body = 'M'+pt(position(0))
  for (let i=0; i<5; i++) body += 'C'+coords(bezier(m.curves[i]).slice(1))
  const inner = bezier(offset(1))
  const outer = bezier(offset(-1)).reverse()
  const cap = position(7)
  const hook = 'M'+pt(inner[0])+' C'+coords(inner.slice(1))+
    ' V'+cap[1]+' H'+(cap[0]+capRadius)+' V'+outer[0][1]+' C'+coords(outer.slice(1))+'Z'
  return '<svg xmlns="http://www.w3.org/2000/svg" width="'+pixels+'" height="'+pixels+'" viewBox="0 0 '+units+' '+units+'">\n'+
    '<rect width="'+units+'" height="'+units+'" fill="'+paper+'"/>\n'+
    '<g fill="'+ink+'"><g transform="'+transform+'">'+
    '<path d="'+body+'" fill="none" stroke="'+ink+'" stroke-width="'+stroke+'" stroke-linecap="round"/>'+
    '<path d="'+hook+'"/>'+circle(cap,capRadius)+circle(dot.center,dot.radius)+'</g></g>\n</svg>\n'
}
function check() {
  for (let i=1;i<m.curves.length;i++) {
    assert.deepEqual(evaluate(m.curves[i-1],1),position(i))
  }
  assert.deepEqual(evaluate(m.hookOffset,0),[m.stroke/2,0])
  assert.deepEqual(evaluate(m.hookOffset,1),[-m.capRadius,0])
  assert.equal(position(6)[0],position(7)[0])
  assert.equal(position(7)[0],m.dot.center[0])
  assert.deepEqual(onCanvas(m.dot.center).map(x=>+x.toFixed(4)),[834.8655,328.55])
  for (const q of [...m.curves,offset(1),offset(-1)]) {
    const b=bezier(q)
    for(let k=0;k<=100;k++) {
      const u=k/100, v=1-u
      const w=[v**3,3*v*v*u,3*v*u*u,u**3]
      evaluate(q,u).forEach((value,j)=>{
        const converted=w.reduce((sum,weight,i)=>sum+weight*b[i][j],0)
        assert.ok(Math.abs(value-converted)<1e-9)
      })
    }
  }
}
if (require.main===module) {
  check()
  for (const mode of Object.keys(m.colors)) {
    const file=path.join(__dirname,'B-Loop-'+mode+'.svg')
    if (process.argv.includes('--check')) assert.equal(fs.readFileSync(file,'utf8'),svg(mode))
    else fs.writeFileSync(file,svg(mode))
  }
  console.log('Mimi B · OK')
}
module.exports={evaluate,position,onCanvas,bezier,svg,check}
