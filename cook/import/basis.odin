package importer

import "mirai:asset"
import "mirai:std/base"

// The space of data at ingest, after the source's axes and units have been baked.
basis_validate :: proc(space:Source_Space,allocator:=context.temp_allocator) -> Error {
    basis,valid:=space_basis(space)
    if !valid {
        return error_make(.Malformed,"invalid import basis: declare three distinct axes, finite positive units and a valid V origin",allocator=allocator)
    }
    if basis.mirrored {
        return error_make(.Malformed,"left-handed import basis: bake the reflection and reverse triangle winding to make it right-handed",allocator=allocator)
    }
    if basis.units!=1 {
        return error_make(.Malformed,"import basis has %g meters per unit: bake it into unit meters (use --scale for a source unit override)",basis.units,allocator=allocator)
    }
    if space!=ENGINE_SPACE {
        return error_make(.Malformed,"import basis must be +Y up, -Z forward with V from the top: bake the source axes and UVs",allocator=allocator)
    }
    return {}
}

@(private)
model_basis_validate :: proc(model:^Imported_Model,allocator:=context.temp_allocator) -> Error {
    if error:=basis_validate(model.space,allocator);error.code!=.None {return error}
    for mesh in model.meshes {
        for &vertex,i in mesh.vertices {
            if !finite3(vertex.position) {
                return error_make(.Malformed,
                    "mesh %s vertex %d position is not a number (NaN or infinite) in meters: check the source and --scale",
                    mesh.name,i,allocator=allocator)
            }
        }
        for &joint,i in mesh.joints {
            for column in 0..<4 {
                if !finite3({joint.inverse_bind[0,column],joint.inverse_bind[1,column],joint.inverse_bind[2,column]}) {
                    return error_make(.Malformed,"mesh %s inverse bind %d is not finite: check the skeleton and --scale",mesh.name,i,allocator=allocator)
                }
            }
        }
    }
    for skeleton in model.skeletons {
        for &bone,i in skeleton.bones {
            q:=bone.rotation
            if bone.parent< -1 || int(bone.parent)>=i || !finite3(bone.translation) ||
                !finite3(bone.scale) || !(abs(q.x*q.x+q.y*q.y+q.z*q.z+q.w*q.w-1)<=1e-3) {
                return error_make(.Malformed,
                    "skeleton %s bone %d has an invalid parent or rest transform: check the rig and --scale",
                    skeleton.name,i,allocator=allocator)
            }
        }
    }
    for clip in model.animations {
        for track in clip.tracks {
            if track.property!=.Position {continue}
            for &key in track.keys {
                if !finite3(key.value.xyz) ||
                    key.tangents && (!finite3(key.in_slope.xyz) || !finite3(key.out_slope.xyz)) {
                    return error_make(.Malformed,"clip %s position track %s is not finite in meters: check the keys and --scale",clip.name,track.target,allocator=allocator)
                }
            }
        }
    }
    return {}
}

// Whether bone i of source and its ancestors are in target with the same rest frames.
@(private)
bone_frames_same :: proc(source,target:[]asset.Skeleton_Bone,i:int) -> bool {
    TOLERANCE :: f32(1e-4)
    near :: proc(a,b:[3]f32) -> bool {
        for i in 0..<3 {
            if abs(a[i]-b[i])>TOLERANCE*max(1,abs(a[i]),abs(b[i])) {return false}
        }
        return true
    }
    from,to:=i,int(asset.skeleton_bone_index(target,source[i].path))
    for from>=0 && to>=0 {
        a,b:=&source[from],&target[to]
        q,r:=a.rotation,b.rotation
        dot:=q.x*r.x+q.y*r.y+q.z*r.z+q.w*r.w
        if a.path!=b.path || !near(a.translation,b.translation) ||
            !near(a.scale,b.scale) || abs(1-abs(dot))>TOLERANCE {break}
        from,to=int(a.parent),int(b.parent)
    }
    return from<0 && to<0
}

// An external clip uses local bone transforms. The tracked bones and their
// ancestors must have the same rest frames in both canonical skeletons.
@(private)
clip_basis_validate :: proc(clip:asset.Animation_Clip_Desc,source,target:[]asset.Skeleton_Bone) -> Error {
    for track in clip.tracks {
        if track.property>.Scale {continue}
        path:=base.name_hash(track.target)
        matched:=false
        for &bone,i in source {
            if bone.target!=path {continue}
            matched=bone_frames_same(source,target,i)
            break
        }
        if !matched {
            return error_make(.Malformed,"clip %s and destination skeleton have different rest frames for %s: export the same rig, or match --scale and --front to the skeleton import",clip.name,track.target)
        }
    }
    return {}
}
