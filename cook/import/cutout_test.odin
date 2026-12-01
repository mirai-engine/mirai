package importer

import "core:fmt"
import "core:slice"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:cook/textures"
import "mirai:std/geom"

// A mask of size² texels: a serrated leaf with a stem, or a cluster of
// round leaves with gaps between them, as an image whose color is that of
// the leaves where the mask keeps them and black where it does not.
@(private="file")
Test_Mask :: enum {Leaf,Cluster}

@(private="file")
mask_kept :: proc(kind:Test_Mask,size:int,x,y:int) -> bool {
    p:=[2]f32{(f32(x)+0.5)/f32(size),(f32(y)+0.5)/f32(size)}
    switch kind {
    case .Leaf:
        if abs(p.x-0.5)<0.012 && p.y>0.85 {return true}
        d:=p-{0.5,0.48}
        angle:=math.atan2(d.y,d.x)
        teeth:=1-0.1*abs(math.mod(angle*7/math.PI+8,1)*2-1)
        return (d.x/0.2)*(d.x/0.2)+(d.y/0.4)*(d.y/0.4)<=teeth*teeth
    case .Cluster:
        centers:=[?][2]f32{{0.2,0.2},{0.33,0.25},{0.25,0.36},{0.7,0.2},{0.82,0.3},{0.7,0.33},{0.2,0.72},{0.34,0.8},{0.22,0.86},{0.72,0.7},{0.84,0.78},{0.66,0.84},{0.5,0.5},{0.6,0.55}}
        for c in centers {
            d:=p-c
            if d.x*d.x+d.y*d.y<=0.065*0.065 {return true}
        }
    }
    return false
}

@(private="file")
mask_source :: proc(kind:Test_Mask,size:int) -> textures.Source {
    texels:=make([]u8,size*size*4,context.temp_allocator)
    for y in 0..<size {
        for x in 0..<size {
            if !mask_kept(kind,size,x,y) {continue}
            at:=(y*size+x)*4
            texels[at],texels[at+1],texels[at+2],texels[at+3]=40,120,30,255
        }
    }
    return textures.rgba8(texels,size,size)
}

@(private="file")
mask_of :: proc(source:textures.Source,cutoff:u8) -> Outline_Mask {
    covered:=make([]bool,source.width*source.height,context.temp_allocator)
    for &c,i in covered {c=source.texels[i*4+3]>=cutoff}
    return {covered,source.width,source.height,1}
}

// The outline of a leaf draws every texel its mask keeps, and none farther
// than it says from them (of a mask wider than OUTLINE_MASK_SIDE, cut on
// cells), on at most OUTLINE_TRIANGLES. A single leaf is drawn as its outline;
// a cluster of leaves keeps its mask on a convex outline that halves the empty
// area of its quad.
@(test)
a_masked_card_becomes_the_outline_its_mask_needs :: proc(t:^testing.T) {
    forest,_:=textures.image_decode(#load("../../demo/assets/forest/leaves_color.png"),context.temp_allocator)
    Case :: struct {name:string,source:textures.Source,leaf:bool,quad:f64}
    cases:=[]Case{
        {"forest leaf",textures.rgba8(forest.pixels,forest.width,forest.height),true,0.417},
        {"serrated leaf",mask_source(.Leaf,128),true,0},
        {"cluster",mask_source(.Cluster,128),false,0},
    }
    for c in cases {
        mask:=mask_of(c.source,128)
        scale:=f32((max(mask.width,mask.height)+OUTLINE_MASK_SIDE-1)/OUTLINE_MASK_SIDE)
        outlines,ok:=mask_outlines(mask,context.temp_allocator)
        if !testing.expectf(t,ok,"%s: outlines",c.name) {continue}
        testing.expectf(t,outlines.leaf==c.leaf,"%s: drawn as its outline %v",c.name,outlines.leaf)
        distance2:=make([]u32,len(mask.covered),context.temp_allocator)
        nearest:=make([]u32,len(mask.covered),context.temp_allocator)
        geom.grid_nearest(mask.covered,mask.width,mask.height,0,nearest,distance2)
        for rung,k in ([2]Outline{outlines.finest,outlines.hull}) {
            drawn:=make([]bool,len(mask.covered),context.temp_allocator)
            first,loop:=0,0
            for loops in rung.set.polygon_loops {
                count:=0
                for size in rung.set.loop_sizes[loop:][:loops] {count+=size}
                points:=rung.set.points[first:][:count]
                indices:[dynamic]u32
                indices.allocator=context.temp_allocator
                geom.polygon_triangulate(points,rung.set.loop_sizes[loop:][:loops],&indices)
                for i:=0;i+2<len(indices);i+=3 {triangle_raster({points[indices[i]],points[indices[i+1]],points[indices[i+2]]},mask.width,mask.height,drawn)}
                first+=count
                loop+=loops
            }
            worst:u32
            for d,at in drawn {
                if d {worst=max(worst,distance2[at])}
                if mask.covered[at] && !d {testing.expectf(t,false,"%s: outline %d leaves out texel %d the mask keeps",c.name,k,at);break}
            }
            error:=f32(math.sqrt(f64(worst)))
            if scale==1 {
                testing.expectf(t,abs(error-rung.error)<1e-3,"%s: outline %d draws %f texels out, not %f",c.name,k,error,rung.error)
            } else {
                testing.expectf(t,error<=rung.error+1e-3,"%s: outline %d draws %f texels out, past its %f",c.name,k,error,rung.error)
            }
            if rung.tolerance>0 {testing.expectf(t,rung.error<=2*rung.tolerance+(2+math.SQRT_TWO)*scale,"%s: outline %d cut at %f draws %f out",c.name,k,rung.tolerance,rung.error)}
            testing.expectf(t,rung.triangles<=OUTLINE_TRIANGLES,"%s: outline %d draws %d triangles",c.name,k,rung.triangles)
        }
        opaque:=0
        for covered in mask.covered {if covered {opaque+=1}}
        quad:=f64(opaque)/f64(mask.width*mask.height)
        if c.quad>0 {testing.expectf(t,abs(quad-c.quad)<0.002,"%s: the quad covers %f",c.name,quad)}
        if !c.leaf {
            hull:=f64(opaque)/outlines.hull.area
            testing.expectf(t,outlines.hull.triangles<=6 && hull>=1.5*quad,"%s: masked on %d triangles covering %f, the quad %f",c.name,outlines.hull.triangles,hull,quad)
        }
    }
}

// A tree read with masked cards: a trunk, leaves of one masked material and
// clusters of another, each card a strip bent along its middle.
@(private="file")
tree_read :: proc(r:^Reader) {
    r.out=context.temp_allocator
    r.meshes.allocator=context.temp_allocator
    r.materials.allocator=context.temp_allocator
    r.images.allocator=context.temp_allocator
    r.material_names.allocator=context.temp_allocator
    no_images:[asset.Material_Map_Kind]int
    for &i in no_images {i=-1}
    material_add(r,"Bark",0,asset.MATERIAL_DEFAULTS,no_images)
    for kind,k in Test_Mask {
        append(&r.images,Imported_Image{name="mask",made=mask_source(kind,128),srgb=true})
        info:=asset.MATERIAL_DEFAULTS
        info.alpha_mode=.Mask
        images:=no_images
        images[.Base_Color]=int(k)
        material_add(r,"Leaves" if kind==.Leaf else "Clusters",int(k)+1,info,images)
    }
    sphere:geom.Mesh_Buffer
    geom.mesh_buffer_init(&sphere,context.temp_allocator)
    geom.sphere_build(&sphere,1,128,64)
    c:struct {vertices:[dynamic]asset.Vertex,indices:[dynamic]u32,sphere:int}
    c.vertices=make([dynamic]asset.Vertex,context.temp_allocator)
    c.indices=make([dynamic]u32,context.temp_allocator)
    for p,at in sphere.positions {append(&c.vertices,test_vertex(p,sphere.normals[at],sphere.uvs[at]))}
    append(&c.indices,..sphere.indices[:])
    c.sphere=len(sphere.indices)
    Strips :: struct {count:int,slot:u32,size:f32}
    for s in ([2]Strips{{48,1,0.3},{24,2,0.6}}) {
        for card in 0..<s.count {
            first:=u32(len(c.vertices))
            base:=geom.Vec3{f32(card%8)*0.7-2.5,1.5+f32(s.slot),f32(card/8)*0.7-2.5}
            for row in 0..<3 {
                for column in 0..<2 {
                    uv:=[2]f32{f32(column),f32(row)*0.5}
                    // The upper half leans up: the strip is bent along its middle.
                    position:=base+{(uv.x-0.5)*s.size,0,f32(row)*0.5*s.size}
                    if row==2 {position=base+{(uv.x-0.5)*s.size,0.3*s.size,0.85*s.size}}
                    v:=test_vertex(position,{0,1,0},uv)
                    v.material=s.slot
                    append(&c.vertices,v)
                }
            }
            append(&c.indices,first,first+2,first+1,first+1,first+2,first+3,first+2,first+4,first+3,first+3,first+4,first+5)
        }
    }
    leaves:=u32(48*12)
    submeshes:=make([]Submesh,3,context.temp_allocator)
    submeshes[0]={index_count=u32(c.sphere),slot=0}
    submeshes[1]={first_index=u32(c.sphere),index_count=leaves,slot=1}
    submeshes[2]={first_index=u32(c.sphere)+leaves,index_count=24*12,slot=2}
    slots:=make([]Imported_Slot,3,context.temp_allocator)
    for &slot,at in slots {slot={id=u32(at)+1,material=at}}
    append(&r.meshes,Imported_Mesh{name="tree",vertices=c.vertices[:],indices=c.indices[:],submeshes=submeshes,slots=slots})
}

// Leaf cards become opaque outlines seen from both sides whose image fills
// what the mask left empty; cluster cards keep their mask on a convex outline.
@(test)
masked_cards_are_cut_to_outlines :: proc(t:^testing.T) {
    r:Reader
    tree_read(&r)
    model_cutouts(&r)
    leaves,clusters:=r.materials[1].info,r.materials[2].info
    testing.expect(t,leaves.alpha_mode==.Opaque && leaves.two_sided,"the leaves are opaque sheets")
    testing.expect(t,clusters.alpha_mode==.Mask && clusters.two_sided,"the clusters keep their mask")
    testing.expect(t,r.images[0].alpha_fill==leaves.alpha_cutoff && r.images[1].alpha_fill==0,"the image of the leaves fills what the mask left empty")
    mesh:=&r.meshes[0]
    for sub in mesh.submeshes {
        for index in mesh.indices[sub.first_index:][:sub.index_count] {
            if mesh.vertices[index].material!=sub.slot {testing.expect(t,false,"a vertex of another slot");break}
        }
    }
    // A cluster card is drawn on a few triangles, a leaf on at most OUTLINE_TRIANGLES.
    cut:=mesh.submeshes[2]
    testing.expectf(t,cut.slot==2 && cut.index_count/3<=24*6,"the clusters draw %d triangles",cut.index_count/3)
    cut=mesh.submeshes[1]
    testing.expectf(t,cut.slot==1 && cut.index_count/3<=48*OUTLINE_TRIANGLES,"the leaves draw %d triangles",cut.index_count/3)
    area:f32
    for k:=cut.first_index;k<cut.first_index+cut.index_count;k+=3 {
        p:[3][3]f32
        for &corner,at in p {corner=mesh.vertices[mesh.indices[k+u32(at)]].position}
        area+=0.5*linalg.length(linalg.cross(p[1]-p[0],p[2]-p[0]))
    }
    quad:=f32(48)*0.3*0.3*0.5*(1+math.sqrt(f32(0.3*0.3+0.35*0.35))/0.15)
    testing.expectf(t,area<0.6*quad,"the leaves draw %f of the %f of their cards",area,quad)
}


// The cards of a material with a program that names its mask, of a skinned
// mesh, of a morphing one, of a submesh of a few of them and of uvs a period
// away or across the edge of the image, which repeats, are cut as those of
// the row material are. A vertex of an outline takes the influences and the
// deltas of the corners of the card where it lies: those of a rigid card
// exactly, those of a card between two bones a blend of both, and the deltas
// of a card that moves. A leaf alone in its mesh, as large as it, keeps its
// mask: its finest outline draws farther past the mask than level 0, drawn
// however near, may.
@(test)
cards_are_cut_alike_whatever_their_material_mesh_siblings_or_period :: proc(t:^testing.T) {
    Case :: struct {name:string,program,skinned,morphing:bool,leaves:int,shift:f32,alone:bool}
    cases:=[]Case{
        {"row",false,false,false,48,0,false},{"program",true,false,false,48,0,false},{"skinned",false,true,false,48,0,false},{"morphing",false,false,true,48,0,false},
        {"a few",false,false,false,4,0,false},{"a period over",false,false,false,48,1,false},{"across the edge",false,false,false,48,-0.25,false},
        {"alone in its mesh",false,false,false,1,0,true},
    }
    reference:int
    for c in cases {
        r:Reader
        tree_read(&r)
        mesh:=&r.meshes[0]
        leaf_vertex :: proc(mesh:^Imported_Mesh,leaf,row,column:int) -> u32 {return mesh.indices[int(mesh.submeshes[1].first_index)+leaf*12]+u32(row*2+column)}
        if c.leaves<48 {
            // The first leaves alone in their submesh.
            leaves:=mesh.submeshes[1]
            dropped:=int(leaves.index_count)-c.leaves*12
            indices:=make([dynamic]u32,0,len(mesh.indices)-dropped,context.temp_allocator)
            append(&indices,..mesh.indices[:int(leaves.first_index)+c.leaves*12])
            append(&indices,..mesh.indices[int(leaves.first_index+leaves.index_count):])
            mesh.indices=indices[:]
            mesh.submeshes[1].index_count=u32(c.leaves*12)
            mesh.submeshes[2].first_index-=u32(dropped)
        }
        if c.alone {
            // The first leaf and nothing else.
            leaves:=mesh.submeshes[1]
            first:=mesh.indices[leaves.first_index]
            vertices:=make([]asset.Vertex,6,context.temp_allocator)
            copy(vertices,mesh.vertices[first:][:6])
            indices:=make([]u32,12,context.temp_allocator)
            for &index,k in indices {index=mesh.indices[int(leaves.first_index)+k]-first}
            mesh.vertices,mesh.indices=vertices,indices
            mesh.submeshes=mesh.submeshes[1:2]
            mesh.submeshes[0].first_index=0
            model_cutouts(&r)
            testing.expectf(t,r.materials[1].info.alpha_mode==.Mask,"%s: the leaf keeps its mask",c.name)
            continue
        }
        if c.shift!=0 {
            for leaf in 0..<48 {
                for k in 0..<6 {mesh.vertices[leaf_vertex(mesh,leaf,k/2,k%2)].uv.x+=c.shift}
            }
        }
        if c.program {
            leaves:=&r.materials[1]
            asset.text_set(leaves.info.program[:],"Leaf")
            // A program and a mask map of its own: its cards are cut to that mask.
            leaves.images[.Mask],leaves.images[.Base_Color]=leaves.images[.Base_Color],-1
        }
        if c.skinned {
            // The even leaves on joint 0; the odd ones from joint 0 at their foot to joint 1 at their tip.
            skin:=make([]asset.Skin_Vertex,len(mesh.vertices),context.temp_allocator)
            for &s in skin {s.weights[0]=255}
            for leaf in 0..<48 {
                for row in 0..<3 {
                    for column in 0..<2 {
                        s:=&skin[leaf_vertex(mesh,leaf,row,column)]
                        s^={joints={0,0,0,0,0,0,0,0},weights={255,0,0,0,0,0,0,0}}
                        if leaf%2==1 && row==1 {s^={joints={0,1,0,0,0,0,0,0},weights={128,127,0,0,0,0,0,0}}}
                        if leaf%2==1 && row==2 {s.joints[0]=1}
                    }
                }
            }
            mesh.skin=skin
        }
        if c.morphing {
            // The even leaves rise by 0.1.
            deltas:=make([dynamic]asset.Morph_Delta,context.temp_allocator)
            for leaf:=0;leaf<48;leaf+=2 {
                for k in 0..<6 {append(&deltas,asset.Morph_Delta{vertex=leaf_vertex(mesh,leaf,k/2,k%2),position={0,0.1,0}})}
            }
            targets:=make([]asset.Morph_Target,1,context.temp_allocator)
            targets[0]={weight=0,first=0,count=u32(len(deltas))}
            asset.text_set(targets[0].name[:],"rise")
            mesh.morphs,mesh.morph_deltas=targets,deltas[:]
        }
        model_cutouts(&r)
        testing.expectf(t,r.materials[1].info.alpha_mode==.Opaque,"%s: the leaves are cut",c.name)
        cut:=mesh.submeshes[1]
        triangles:=int(cut.index_count/3)
        if c.name=="row" {reference=triangles}
        testing.expectf(t,triangles*48==reference*c.leaves,"%s: the leaves draw %d triangles, those of the row material %d",c.name,triangles,reference*c.leaves/48)
        if c.skinned {
            testing.expect_value(t,len(mesh.skin),len(mesh.vertices))
            for leaf in 0..<c.leaves {
                blended:=false
                for index in mesh.indices[int(cut.first_index)+leaf*(int(cut.index_count)/c.leaves):][:int(cut.index_count)/c.leaves] {
                    s:=mesh.skin[index]
                    sum:=0
                    for w in s.weights {sum+=int(w)}
                    testing.expect_value(t,sum,255)
                    if leaf%2==0 {
                        if s.joints[0]!=0 || s.weights[0]!=255 {testing.expectf(t,false,"a vertex of a rigid leaf has %v",s);break}
                    } else {
                        for w,j in s.weights {if w>0 && s.joints[j]>1 {testing.expectf(t,false,"a vertex of a bent leaf has %v",s)}}
                        blended||=s.weights[0]>0 && s.weights[1]>0
                    }
                }
                if leaf%2==1 {testing.expectf(t,blended,"leaf %d between two bones blends them",leaf)}
            }
        }
        if c.morphing {
            moved:=make(map[u32][3]f32,context.temp_allocator)
            target:=mesh.morphs[0]
            for delta in mesh.morph_deltas[target.first:][:target.count] {moved[delta.vertex]=delta.position}
            for leaf in 0..<c.leaves {
                for index in mesh.indices[int(cut.first_index)+leaf*(int(cut.index_count)/c.leaves):][:int(cut.index_count)/c.leaves] {
                    delta,found:=moved[index]
                    if leaf%2==0 && (!found || linalg.length(delta-[3]f32{0,0.1,0})>1e-5) || leaf%2==1 && found {testing.expectf(t,false,"leaf %d moves %v",leaf,delta);break}
                }
            }
        }
    }
}

// A card over a mask of 8192 texels a side, a disk that keeps every texel
// whose centre is within its radius, is cut on cells within the memory its
// side allows: its outlines hold every texel the disk keeps and draw none
// farther from it than its error says.
@(test)
a_mask_of_any_size_cuts_within_bounded_memory :: proc(t:^testing.T) {
    SIDE :: 8192
    center:=[2]f32{0.5*SIDE,0.48*SIDE}
    radius:=f32(0.4*SIDE)
    covered:=make([]bool,SIDE*SIDE,context.temp_allocator)
    for y in 0..<SIDE {
        for x in 0..<SIDE {
            d:=[2]f32{f32(x)+0.5,f32(y)+0.5}-center
            covered[y*SIDE+x]=d.x*d.x+d.y*d.y<=radius*radius
        }
    }
    outlines,ok:=mask_outlines({covered,SIDE,SIDE,1},context.temp_allocator)
    if !testing.expect(t,ok && outlines.leaf,"the disk is cut") {return}
    for rung,k in ([2]Outline{outlines.finest,outlines.hull}) {
        first,loop:=0,0
        for loops in rung.set.polygon_loops {
            count:=0
            for size in rung.set.loop_sizes[loop:][:loops] {count+=size}
            points:=rung.set.points[first:][:count]
            indices:[dynamic]u32
            indices.allocator=context.temp_allocator
            geom.polygon_triangulate(points,rung.set.loop_sizes[loop:][:loops],&indices)
            // What it draws of the rectangle, by texels 32 apart, is within its error of the disk; the texels the disk keeps nearest its edge are inside.
            holds :: proc(points:[]geom.Vec2,indices:[]u32,p:geom.Vec2) -> bool {
                for i:=0;i+2<len(indices);i+=3 {
                    a,b,c:=points[indices[i]],points[indices[i+1]],points[indices[i+2]]
                    e0,e1,e2:=orient(a,b,p),orient(b,c,p),orient(c,a,p)
                    if e0>=0 && e1>=0 && e2>=0 || e0<=0 && e1<=0 && e2<=0 {return true}
                }
                return false
            }
            worst:f32
            for y:=f32(0.5);y<SIDE;y+=32 {
                for x:=f32(0.5);x<SIDE;x+=32 {
                    if !holds(points,indices[:],{x,y}) {continue}
                    d:=[2]f32{x,y}-center
                    worst=max(worst,math.sqrt(d.x*d.x+d.y*d.y)-radius)
                }
            }
            testing.expectf(t,worst<=rung.error,"outline %d draws %f texels out, past its %f",k,worst,rung.error)
            for step in 0..<4096 {
                angle:=f32(step)*math.TAU/4096
                p:=center+[2]f32{math.cos(angle),math.sin(angle)}*(radius-0.75)
                texel:=[2]f32{math.floor(p.x)+0.5,math.floor(p.y)+0.5}
                d:=texel-center
                if d.x*d.x+d.y*d.y>radius*radius {continue}
                if !holds(points,indices[:],texel) {testing.expectf(t,false,"outline %d leaves out the texel %v the disk keeps",k,texel);break}
            }
            first+=count
            loop+=loops
        }
    }
}

// An allocator that fails every allocation past its first `room` bytes.
@(private="file")
Failing :: struct {arena:mem.Arena,buffer:[]u8}

@(private="file")
failing_allocator :: proc(f:^Failing,room:int) -> mem.Allocator {
    f.buffer=make([]u8,room,context.allocator)
    mem.arena_init(&f.arena,f.buffer)
    failing :: proc(data:rawptr,mode:mem.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,mem.Allocator_Error) {
        f:=(^Failing)(data)
        if (mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed) && f.arena.offset+size+alignment>len(f.arena.data) {return nil,.Out_Of_Memory}
        return mem.arena_allocator_proc(&f.arena,mode,size,alignment,old_memory,old_size,loc)
    }
    return {failing,f}
}

// Without the memory to cut them, the cards of a model keep their mask and
// the import goes on: whatever allocation fails, nothing crashes, and the
// model is cut whole or not at all.
@(test)
cards_without_memory_keep_their_mask :: proc(t:^testing.T) {
    for room in ([]int{0,1<<10,64<<10,1<<20,8<<20,32<<20,96<<20}) {
        r:Reader
        tree_read(&r)
        mesh:=r.meshes[0]
        f:Failing
        failing:=failing_allocator(&f,room)
        {
            context.allocator=failing
            context.temp_allocator=failing
            r.out=failing
            model_cutouts(&r)
        }
        r.out=context.temp_allocator
        delete(f.buffer)
        // All of the model is cut, or nothing of it.
        if r.materials[1].info.alpha_mode==.Mask {
            testing.expectf(t,len(r.materials)==3 && len(r.meshes[0].indices)==len(mesh.indices),"%d bytes: the leaves keep their mask and the mesh is as it was",room)
        } else {
            testing.expectf(t,len(r.meshes[0].indices)!=len(mesh.indices),"%d bytes: the leaves are cut",room)
        }
    }
}
