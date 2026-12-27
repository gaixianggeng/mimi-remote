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

function glyph(color) {
  const {center,scale,shearX} = m.transform
  const {stroke,dot,capRadius} = m
  const transform = 'translate('+pt(center)+') scale('+scale+') matrix(1 0 '+shearX+' 1 0 0)'
  let body = 'M'+pt(position(0))
  for (let i=0; i<5; i++) body += 'C'+coords(bezier(m.curves[i]).slice(1))
  const inner = bezier(offset(1))
  const outer = bezier(offset(-1)).reverse()
  const cap = position(7)
  const hook = 'M'+pt(inner[0])+' C'+coords(inner.slice(1))+
    ' V'+cap[1]+' H'+(cap[0]+capRadius)+' V'+outer[0][1]+' C'+coords(outer.slice(1))+'Z'
  return '<g fill="'+color+'"><g transform="'+transform+'">'+
    '<path d="'+body+'" fill="none" stroke="'+color+'" stroke-width="'+stroke+'" stroke-linecap="round"/>'+
    '<path d="'+hook+'"/>'+circle(cap,capRadius)+circle(dot.center,dot.radius)+'</g></g>'
}

function svg(mode) {
  const [paper,ink] = m.colors[mode]
  const {pixels,units} = m
  return '<svg xmlns="http://www.w3.org/2000/svg" width="'+pixels+'" height="'+pixels+'" viewBox="0 0 '+units+' '+units+'">\n'+
    '<rect width="'+units+'" height="'+units+'" fill="'+paper+'"/>\n'+
    glyph(ink)+'\n</svg>\n'
}

// 菜单栏模板只保留回环轮廓和 Alpha，由系统按菜单栏外观着色。
function menubarSvg() {
  const {width,height,viewBox} = m.menubar
  return '<svg xmlns="http://www.w3.org/2000/svg" width="'+width+'" height="'+height+'" viewBox="'+viewBox.join(' ')+'">\n'+
    glyph('#000000')+'\n</svg>\n'
}

const linuxTrayColor = '#2e3436'
const linuxTrayLayout = {
  normal: { loop: [1, 5.4, 22] },
  attention: { loop: [0.8, 6.7, 17.8], bang: { x: 21.4, top: 6.4, bottom: 12.4, dotY: 15.4 } },
  offline: { loop: [2.2, 1.8, 19.6], pause: { y: 16.2, width: 3.4, height: 5.5, radius: 1.2, gap: 2 } }
}
const linuxTrayFiles = {
  normal: 'mimi-remote-symbolic.svg',
  attention: 'mimi-remote-attention-symbolic.svg',
  offline: 'mimi-remote-offline-symbolic.svg'
}

function loopInBox([x, y, width], color) {
  const [vx, vy, vw] = m.menubar.viewBox
  const scale = (width / vw).toFixed(9)
  return '<g transform="translate('+x+' '+y+') scale('+scale+') translate('+(-vx)+' '+(-vy)+')">'+
    glyph(color)+'</g>'
}

// Finder 的图标中心分别在 (170,185) 和 (490,185)，箭头保留在两个拖放区域之间。
function installerSvg() {
  return `<svg xmlns="http://www.w3.org/2000/svg" width="660" height="400" viewBox="0 0 660 400">
<defs>
<linearGradient id="paper" x1="0" y1="0" x2="1" y2="1">
<stop stop-color="#edddfa"/><stop offset="0.28" stop-color="#fcf7f3"/>
<stop offset="0.70" stop-color="#fcf7f3"/><stop offset="1" stop-color="#dcedfe"/>
</linearGradient>
<linearGradient id="arrow">
<stop stop-color="#c997ff"/><stop offset="1" stop-color="#70d6ff"/>
</linearGradient>
</defs>
<rect width="660" height="400" fill="url(#paper)"/>
<path d="M258 193 C259 200 269 209 294 207 C323 205 352 187 390 199 L383 202 Q381 206 385 206 L401 200 L386 189 Q382 188 384 192 L390 196 C353 183 321 199 293 201 C274 203 265 199 262 192 Q259 189 258 193Z" fill="url(#arrow)"/>
<g opacity="0.09">${loopInBox([540, 322, 90], m.colors.light[1])}</g>
</svg>
`
}

// Linux symbolic 状态图标：正常显示回环，需要处理在右侧加感叹号，已停止在下方加暂停条。
function linuxTraySvg(state) {
  const layout = linuxTrayLayout[state]
  assert.ok(layout, 'unknown Linux tray state: '+state)
  let body = loopInBox(layout.loop, linuxTrayColor)
  if (layout.bang) {
    const {x, top, bottom, dotY} = layout.bang
    body += '<path d="M'+x+' '+top+'V'+bottom+'" fill="none" stroke="'+linuxTrayColor+'" stroke-width="2.2" stroke-linecap="round"/>'+
      '<circle cx="'+x+'" cy="'+dotY+'" r="1.35" fill="'+linuxTrayColor+'"/>'
  }
  if (layout.pause) {
    const {y, width, height, radius, gap} = layout.pause
    const start = (24 - (width * 2 + gap)) / 2
    body += '<g fill="'+linuxTrayColor+'">'+
      '<rect x="'+start+'" y="'+y+'" width="'+width+'" height="'+height+'" rx="'+radius+'"/>'+
      '<rect x="'+(start + width + gap)+'" y="'+y+'" width="'+width+'" height="'+height+'" rx="'+radius+'"/></g>'
  }
  return '<svg xmlns="http://www.w3.org/2000/svg" width="128" height="128" viewBox="0 0 24 24">\n'+
    body+'\n</svg>\n'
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
  assert.ok(Math.abs(m.menubar.viewBox[2]/m.menubar.viewBox[3]-m.menubar.width/m.menubar.height)<1e-9)
  for (const {loop:[x,y,width]} of Object.values(linuxTrayLayout)) {
    assert.ok(x >= 0 && y >= 0 && x+width <= 24 && y+width*m.menubar.viewBox[3]/m.menubar.viewBox[2] <= 24)
  }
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
  const trayDir = path.join(__dirname,'..','..','..','cmd','mimi-remote-tray','assets')
  const targets = [['Mimi-MenuBar.svg', menubarSvg()], ['Mimi-Installer.svg', installerSvg()]]
  for (const mode of Object.keys(m.colors)) {
    targets.push(['B-Loop-'+mode+'.svg', svg(mode)])
  }
  const outputs = targets.map(([name,content]) => [path.join(__dirname,name),content])
  for (const [state,name] of Object.entries(linuxTrayFiles)) {
    outputs.push([path.join(trayDir,name), linuxTraySvg(state)])
  }
  for (const [file, content] of outputs) {
    if (process.argv.includes('--check')) assert.equal(fs.readFileSync(file,'utf8'),content)
    else fs.writeFileSync(file,content)
  }
  console.log('Mimi B · OK')
}
module.exports={evaluate,position,onCanvas,bezier,svg,menubarSvg,linuxTraySvg,check}
