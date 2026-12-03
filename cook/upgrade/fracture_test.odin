package upgrade

import "core:testing"
import "mirai:asset"
import "mirai:std/base"

// A .fracture as version 4 stored it, and as version 5 does.
@(private="file") Piece_4 :: struct {first_vertex,vertex_count,first_index,index_count:u32,cluster:i32,anchor:bool}
@(private="file") Piece_5 :: struct {first_vertex,vertex_count,first_index,index_count:u32,anchor:bool}
@(private="file") Connection :: struct {a,b:u32,area,strength:f32}
@(private="file") Cluster_4 :: struct {parent:i32,strength:f32}
@(private="file") Cluster_Hull_4 :: struct {first_point,point_count:u32}
@(private="file") Info :: struct {source_mesh:base.Asset_Id}

// A fracture of version 4 loses its clusters, and the cluster of each piece, and its bonds take
// their strength as a speed: 500 N s/m2, the default, is 8 m/s, and 0 still takes the Destructible's.
@(test)
a_fracture_of_version_4_loses_its_clusters_and_bonds_by_speed :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    id:=base.Asset_Id{0xf4,1}
    doc:asset.Document;asset.document_init(&doc,FRACTURE_KIND,id);defer asset.document_destroy(&doc)
    doc.kind_version=4
    info:=Info{{42,3}}
    pieces:=[3]Piece_4{{0,4,0,12,0,true},{4,4,12,12,1,false},{8,4,24,12,-1,false}}
    connections:=[3]Connection{{0,1,.5,500},{0,2,.25,0},{1,2,1,125}}
    clusters:=[2]Cluster_4{{-1,100},{0,50}}
    hulls:=[2]Cluster_Hull_4{{0,4},{4,4}}
    points:[8][3]f32
    indices:[36]u32
    _,e1:=asset.document_put_row(&doc,&types,"fracture",&info)
    _,e2:=asset.document_put(&doc,&types,"pieces",pieces[:])
    _,e3:=asset.document_put(&doc,&types,"connections",connections[:])
    _,e4:=asset.document_put(&doc,&types,"clusters",clusters[:])
    _,e5:=asset.document_put(&doc,&types,"cluster_hulls",hulls[:])
    _,e6:=asset.document_put(&doc,&types,"cluster_points",points[:])
    _,e7:=asset.document_put(&doc,&types,"indices",indices[:],{.Bulk})
    if !testing.expect(t,e1==.None && e2==.None && e3==.None && e4==.None && e5==.None && e6==.None && e7==.None) {return}
    old,encode:=asset.document_bytes(&doc);defer delete(old)
    if !testing.expect_value(t,encode,asset.Error.None) {return}

    c:=Context{types=&types}
    out,changed,error:=bytes(old,&c,steps());defer delete(out)
    if !testing.expect(t,changed && error==.None) {return}
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&file,out),asset.Error.None) {return}
    defer asset.asset_close(&file)
    testing.expect_value(t,file.blob.header.kind_version,u16(5))
    testing.expect_value(t,file.blob.header.id,id)
    for gone in ([3]string{"clusters","cluster_hulls","cluster_points"}) {
        _,found:=asset.asset_table(&file,gone)
        testing.expectf(t,!found,"%s is still there",gone)
    }
    if read,read_error:=asset.asset_row(&file,&types,"fracture",Info);testing.expect_value(t,read_error,asset.Error.None) {testing.expect_value(t,read^,info)}
    read_pieces,piece_error:=asset.asset_rows(&file,&types,"pieces","",Piece_5)
    if testing.expect(t,piece_error==.None && len(read_pieces)==3) {
        testing.expect_value(t,read_pieces[0],Piece_5{0,4,0,12,true})
        testing.expect_value(t,read_pieces[2],Piece_5{8,4,24,12,false})
    }
    read_connections,connection_error:=asset.asset_rows(&file,&types,"connections","",Connection)
    if testing.expect(t,connection_error==.None && len(read_connections)==3) {
        testing.expect_value(t,read_connections[0],Connection{0,1,.5,8})
        testing.expect_value(t,read_connections[1],Connection{0,2,.25,0})
        testing.expect_value(t,read_connections[2],Connection{1,2,1,2})
    }
    _,again,again_error:=bytes(out,&c,steps())
    testing.expect(t,!again && again_error==.None)
}
